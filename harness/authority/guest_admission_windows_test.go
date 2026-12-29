//go:build qualification && guestapi && windows

package nativeissuer

import (
    "bufio"
    "context"
    "crypto/ed25519"
    "encoding/hex"
    "encoding/json"
    "errors"
    "os"
    "os/exec"
    "path/filepath"
    "strings"
    "strconv"
    "syscall"
    "unsafe"
    "sync/atomic"
    "testing"
    "time"

    "winbot/nativeissuer/internal/jobguard"
)

// Only the disposable test driver sees the fixture control channel.
// Signing, observation and stop are never routes of the ASGI application.
func TestGuestAdmissionBridge(t *testing.T) { exerciseGuestAdmission(t,nil) }

func TestGuestLostReply(t *testing.T) { runGuestCase(t,nil,true) }

func exerciseGuestAdmission(t *testing.T, probe func(*testing.T,uintptr,uint32)) {
    runGuestCase(t,probe,false)
}

func runGuestCase(t *testing.T, probe func(*testing.T,uintptr,uint32), lose bool) {
    f:=brokerCase(t,Automation)
    dir:=t.TempDir()
    t.Setenv("RUNNER_TEMP",dir)
    t.Setenv("APPDATA",dir)
    exe:=filepath.Join(os.Getenv("SystemRoot"),"System32","WindowsPowerShell","v1.0","powershell.exe")
    script,err:=filepath.Abs("internal/roundtrip.ps1")
    if err!=nil {t.Fatal(err)}
    receipt:=filepath.Join(dir,"receipt")
    args:=[]string{"-STA","-NoProfile","-File",script,"-Receipt",receipt,"-HoldOpen"}
    x,y:=pinFixture(t,exe),pinFixture(t,script)
    t.Cleanup(func(){x.Close();y.Close()})
    digest:=measureFixture(t,x,y,args)
    var calls atomic.Int32
    prepare:=func()(*jobguard.Worker,[32]byte,error){
        if calls.Add(1)!=1 {return nil,[32]byte{},ErrDenied}
        actual:=measureFixture(t,x,y,args)
        w,e:=jobguard.Prepare(exe,args...)
        return w,actual,e
    }
    b:=f.open(t,digest,prepare)
    ctx,cancel:=context.WithTimeout(context.Background(),45*time.Second)
    defer cancel()
    cmd:=exec.CommandContext(ctx,"python","-I","-B","../api/tests/test_guest_admission.py")
    if lose {cmd.Args=append(cmd.Args,"--lost-reply")}
    cmd.Stderr=os.Stderr
    in,e:=cmd.StdinPipe()
    if e!=nil {t.Fatal(e)}
    out,e:=cmd.StdoutPipe()
    if e!=nil {t.Fatal(e)}
    if e=cmd.Start();e!=nil {t.Fatal(e)}
    waited:=false
    defer func(){if !waited {cancel();in.Close();cmd.Wait()}}()
    enc:=json.NewEncoder(in)
    send:=func(v any){if enc.Encode(v)!=nil {t.Fatal("fixture reply lost")}}
    send(map[string]any{"session":f.scope.Session,"caller":hex.EncodeToString(f.scope.Caller[:]),"operation":hex.EncodeToString(f.scope.Operation[:]),"role":"automation"})
    var owner,caller []byte
    var output,before string
    var sequence []string
    scan:=bufio.NewScanner(out)
    for scan.Scan(){
        var req struct{Mode,Owner,Caller string}
        if json.Unmarshal(scan.Bytes(),&req)!=nil {t.Fatal("bad fixture frame")}
        sequence=append(sequence,req.Mode)
        switch req.Mode {
        case "challenge":
            owner,caller,e=b.Challenge("run-enrolled",f.scope,30*time.Second)
            if e!=nil {t.Fatal("challenge failed")}
            send([]string{hex.EncodeToString(owner),hex.EncodeToString(caller)})
        case "fixture-proof":
            if len(owner)==0 || req.Owner!=hex.EncodeToString(owner) || req.Caller!=hex.EncodeToString(caller) {t.Fatal("messages changed")}
            send([]string{hex.EncodeToString(ed25519.Sign(f.owner,owner)),hex.EncodeToString(ed25519.Sign(f.caller,caller))})
            owner,caller=nil,nil
        case "dispatch":
            a,ae:=hex.DecodeString(req.Owner)
            c,ce:=hex.DecodeString(req.Caller)
            if ae!=nil || ce!=nil {t.Fatal("invalid proof encoding")}
            e=b.Dispatch("run-enrolled",f.scope,a,c)
            switch {
            case e==nil && lose:
                if err:=in.Close();err!=nil {t.Fatal("could not cut reply pipe")}
            case e==nil:send("started")
            case errors.Is(e,ErrDenied):send("denied")
            default:send("unknown")
            }
        case "fixture-check":
            if calls.Load()!=0 || b.Status().Starts!=0 || !b.Status().Pending {t.Fatal("early preparation")}
            if _,e=os.Stat(receipt);!os.IsNotExist(e){t.Fatal("early effect")}
            send("clean")
        case "fixture-restart":
            folder:=marker(t,receipt)
            root,re:=os.Stat(dir)
            parent,pe:=os.Stat(filepath.Dir(folder))
            info,ie:=os.Lstat(folder)
            if re!=nil || pe!=nil || ie!=nil || !os.SameFile(root,parent) || !info.IsDir() || info.Mode()&os.ModeSymlink!=0 {t.Fatal("unexpected output root")}
            pid,err:=strconv.ParseUint(marker(t,filepath.Join(folder,"ready")),10,32)
            if err!=nil || pid==0 {t.Fatal("missing process identity")}
            output=filepath.Join(folder,"result.txt")
            before=marker(t,output)
            s:=b.Status()
            if !strings.HasPrefix(before,"ไทย-") || s.Starts!=1 || !s.State.LeaseActive || !s.State.WorkerAttached {t.Fatal("effect or lease missing")}
            h,err:=syscall.OpenProcess(0x101000,false,uint32(pid))
            if err!=nil {t.Fatal("no live target")}
            defer syscall.CloseHandle(h)
            var session,actualPID uint32
            ok,_,_:=syscall.NewLazyDLL("kernel32.dll").NewProc("ProcessIdToSessionId").Call(uintptr(pid),uintptr(unsafe.Pointer(&session)))
            if ok==0 || session!=f.scope.Session {t.Fatal("target session changed")}
            ui:=syscall.NewLazyDLL("user32.dll")
            title,_:=syscall.UTF16PtrFromString("Round trip")
            hwnd,_,_:=ui.NewProc("FindWindowW").Call(0,uintptr(unsafe.Pointer(title)))
            ui.NewProc("GetWindowThreadProcessId").Call(hwnd,uintptr(unsafe.Pointer(&actualPID)))
            if hwnd==0 || actualPID!=uint32(pid) {t.Fatal("window identity mismatch")}
            if probe!=nil {probe(t,hwnd,actualPID)}
            if state,e:=syscall.WaitForSingleObject(h,0);state!=258 || e!=nil || !b.Status().State.LeaseActive {t.Fatal("premature exit")}
            if b.Stop()!=nil || b.Close()!=nil {t.Fatal("stop unresolved")}
            if s=b.Status();!s.Stopped || !s.State.MonitorEnded || s.State.WorkerAttached || s.State.DrainUnknown {t.Fatal("unclean drain")}
            if state,e:=syscall.WaitForSingleObject(h,0);state!=0 || e!=nil {t.Fatal("target survived stop")}
            b=f.open(t,digest,prepare)
            if lose {
                a,c:=f.sign(t,b)
                if !errors.Is(b.Dispatch("run-enrolled",f.scope,a,c),ErrDenied) {t.Fatal("ambiguous replay disposition")}
            } else {send("reopened")}
        default:t.Fatal("unexpected fixture request")
        }
    }
    in.Close()
    err=cmd.Wait()
    waited=true
    if scan.Err()!=nil || err!=nil {t.Fatal("driver failed")}
    expected:="challenge,fixture-proof,dispatch,fixture-check,dispatch,dispatch,fixture-restart,challenge,fixture-proof,dispatch"
    if lose {expected="challenge,fixture-proof,dispatch,fixture-check,dispatch,fixture-restart"}
    if strings.Join(sequence,",")!=expected {t.Fatal("unexpected broker traffic")}
    time.Sleep(500*time.Millisecond)
    if calls.Load()!=1 || b.Status().Starts!=0 || marker(t,output)!=before {t.Fatal("repeated or late effect")}
    if lose {t.Log("reply pipe closed after start, unknown latched, no retry, effect reconciled and replay denied")}
    t.Log("ASGI proof verified, one saved effect, clean stop, replay refused across reopen")
}
