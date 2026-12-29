//go:build qualification && windows

package nativeissuer

import (
    "context"
    "crypto/ed25519"
    "crypto/rand"
    "errors"
    "os"
    "path/filepath"
    "strings"
    "strconv"
    "syscall"
    "unsafe"
    "sync"
    "sync/atomic"
    "testing"
    "time"

    "winbot/nativeissuer/internal/jobguard"
)

type brokerFixture struct {
    owner,caller ed25519.PrivateKey
    scope BrokerScope
    path string
}

func brokerCase(t *testing.T,kind PrincipalKind) brokerFixture {
    t.Helper()
    d,e:=controllerDesktop()
    if e!=nil {t.Fatal(e)}
    _,owner,e:=ed25519.GenerateKey(rand.Reader)
    if e!=nil {t.Fatal(e)}
    key,caller,e:=ed25519.GenerateKey(rand.Reader)
    if e!=nil {t.Fatal(e)}
    path:=filepath.Join(t.TempDir(),"history")
    if e=os.WriteFile(path,nil,0600);e!=nil {t.Fatal(e)}
    return brokerFixture{owner,caller,BrokerScope{[32]byte(key),kind,[32]byte{16},d.session},path}
}

func (f brokerFixture) open(t *testing.T, digest [32]byte, prepare func()(*jobguard.Worker,[32]byte,error)) *Broker {
    t.Helper()
    b,e:=OpenBroker(context.Background(),f.path,[32]byte(f.owner.Public().(ed25519.PublicKey)),f.scope,digest,prepare)
    if e!=nil {t.Fatal(e)}
    t.Cleanup(func(){if err:=b.Close();err!=nil {t.Error(err)}})
    return b
}

func (f brokerFixture) sign(t *testing.T,b *Broker)([]byte,[]byte) {
    t.Helper()
    o,c,e:=b.Challenge("run-enrolled",f.scope,30*time.Second)
    if e!=nil {t.Fatal(e)}
    return ed25519.Sign(f.owner,o),ed25519.Sign(f.caller,c)
}

func TestBrokerOwnedTask(t *testing.T) { exerciseBrokerDesktop(t,nil) }

func exerciseBrokerDesktop(t *testing.T, probe func(*testing.T,uintptr,uint32)) {
    f:=brokerCase(t,Automation)
    dir:=t.TempDir()
    t.Setenv("RUNNER_TEMP",dir)
    t.Setenv("APPDATA",dir)
    exe:=filepath.Join(os.Getenv("SystemRoot"),"System32","WindowsPowerShell","v1.0","powershell.exe")
    script,e:=filepath.Abs("internal/roundtrip.ps1")
    if e!=nil {t.Fatal(e)}
    receipt:=filepath.Join(dir,"receipt")
    args:=[]string{"-STA","-NoProfile","-File",script,"-Receipt",receipt,"-HoldOpen"}
    x,y:=pinFixture(t,exe),pinFixture(t,script)
    t.Cleanup(func(){x.Close();y.Close()})
    digest:=measureFixture(t,x,y,args)
    var calls atomic.Int32
    prepare:=func()(*jobguard.Worker,[32]byte,error){
        if calls.Add(1)!=1 {return nil,[32]byte{},ErrDenied}
        actual:=measureFixture(t,x,y,args)
        w,err:=jobguard.Prepare(exe,args...)
        return w,actual,err
    }
    b:=f.open(t,digest,prepare)
    owner,caller:=f.sign(t,b)
    for _,route:=range []string{"","run","run-enrolled/","RUN-ENROLLED","alternate"} {
        if _,_,err:=b.Challenge(route,f.scope,time.Second);err==nil {t.Fatal("alternate challenge")}
        if b.Dispatch(route,f.scope,owner,caller)==nil {t.Fatal("alternate dispatch")}
    }
    for i:=0;i<4;i++ {
        altered:=f.scope
        switch i {case 0:altered.Session++;case 1:altered.Kind=Agent;case 2:altered.Operation[0]++;case 3:altered.Caller[0]++}
        if _,_,err:=b.Challenge("run-enrolled",altered,time.Second);err==nil {t.Fatal("scope challenge")}
        if b.Dispatch("run-enrolled",altered,owner,caller)==nil {t.Fatal("scope dispatch")}
    }
    if b.Dispatch("run-enrolled",f.scope,caller,owner)==nil || b.Dispatch("run-enrolled",f.scope,owner,nil)==nil {t.Fatal("invalid proof")}
    if calls.Load()!=0 || !b.Status().Pending {t.Fatal("unauthorized preparation")}
    if _,err:=os.Stat(receipt);!os.IsNotExist(err){t.Fatal("unexpected effect")}
    var group sync.WaitGroup
    var started,refused atomic.Int32
    for i:=0;i<16;i++ {
        group.Add(1)
        go func(){
            defer group.Done()
            err:=b.Dispatch("run-enrolled",f.scope,owner,caller)
            if err==nil {started.Add(1)} else if errors.Is(err,ErrDenied){refused.Add(1)}
        }()
    }
    group.Wait()
    if started.Load()!=1 || refused.Load()!=15 || calls.Load()!=1 {t.Fatal("single admission failed")}
    folder:=marker(t,receipt)
    root,err:=os.Stat(dir)
    parent,pe:=os.Stat(filepath.Dir(folder))
    info,ie:=os.Lstat(folder)
    if err!=nil || pe!=nil || ie!=nil || !os.SameFile(root,parent) || !info.IsDir() || info.Mode()&os.ModeSymlink!=0 {t.Fatal("unexpected output root")}
    // The form writes three successive values. Wait for its completion
    // marker before reading the independently saved final value.
    pid,err:=strconv.ParseUint(marker(t,filepath.Join(folder,"ready")),10,32)
    if err!=nil || pid==0 {t.Fatal("missing process identity")}
    output:=filepath.Join(folder,"result.txt")
    before:=marker(t,output)
    if !strings.HasPrefix(before,"ไทย-") {t.Fatal("missing saved effect")}
    if s:=b.Status();s.Starts!=1 || s.Denials!=35 || !s.State.LeaseActive || !s.State.WorkerAttached {t.Fatal("missing admission receipt")}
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
    if b.Stop()!=nil || b.Close()!=nil {t.Fatal("stop or close unresolved")}
    if s:=b.Status();!s.Stopped || !s.State.MonitorEnded || s.State.WorkerAttached || s.State.DrainUnknown {t.Fatal("unclean drain")}
    if state,e:=syscall.WaitForSingleObject(h,0);state!=0 || e!=nil {t.Fatal("target survived stop")}
    next:=f.open(t,digest,prepare)
    a,c:=f.sign(t,next)
    if next.Dispatch("run-enrolled",f.scope,a,c)==nil || calls.Load()!=1 {t.Fatal("replay after reopen")}
    time.Sleep(500*time.Millisecond)
    if marker(t,output)!=before {t.Fatal("late effect")}
    t.Log("20 invalid requests refused before preparation, 1 of 16 admitted, saved output verified, stopped and replay refused")
}

func TestBrokerStopDuringPreparation(t *testing.T) {
    f:=brokerCase(t,Agent)
    entered,release:=make(chan struct{}),make(chan struct{})
    var once sync.Once
    unblock:=func(){once.Do(func(){close(release)})}
    digest:=[32]byte{17}
    b:=f.open(t,digest,func()(*jobguard.Worker,[32]byte,error){
        close(entered)
        <-release
        return nil,[32]byte{},ErrDenied
    })
    defer unblock()
    a,c:=f.sign(t,b)
    result:=make(chan error,1)
    go func(){result<-b.Dispatch("run-enrolled",f.scope,a,c)}()
    select {case <-entered:case <-time.After(5*time.Second):t.Fatal("not preparing")}
    if !errors.Is(b.Stop(),ErrOutcomeUnknown) || !errors.Is(b.Close(),ErrOutcomeUnknown) {t.Fatal("false drain")}
    if j,e:=loadFence(f.path,false);e==nil || j!=nil {t.Fatal("history released early")}
    unblock()
    select {case e:=<-result:if e==nil {t.Fatal("stale dispatch")};case <-time.After(5*time.Second):t.Fatal("prepare hung")}
    if b.Close()!=nil || b.Status().Starts!=0 {t.Fatal("unresolved stop")}
    if _,_,e:=b.Challenge("run-enrolled",f.scope,time.Second);e==nil {t.Fatal("reopened")}
}

func TestBrokerStaleSessionAndExpiry(t *testing.T) {
    f:=brokerCase(t,Agent)
    digest:=[32]byte{8}
    var calls atomic.Int32
    prepare:=func()(*jobguard.Worker,[32]byte,error){calls.Add(1);return nil,digest,ErrDenied}
    wrong:=f.scope
    wrong.Session++
    if b,e:=OpenBroker(context.Background(),f.path,[32]byte(f.owner.Public().(ed25519.PublicKey)),wrong,digest,prepare);e==nil || b!=nil {t.Fatal("foreign session")}
    b:=f.open(t,digest,prepare)
    a,c,e:=b.Challenge("run-enrolled",f.scope,20*time.Millisecond)
    if e!=nil {t.Fatal(e)}
    time.Sleep(60*time.Millisecond)
    if b.Dispatch("run-enrolled",f.scope,ed25519.Sign(f.owner,a),ed25519.Sign(f.caller,c))==nil || calls.Load()!=0 {t.Fatal("expired challenge")}
}
