//go:build qualification

package nativeissuer

import (
 "crypto/sha256"
 "encoding/binary"
 "encoding/json"
 "fmt"
 "io"
 "net"
 "os"
 "path/filepath"
 "runtime"
 "strconv"
 "strings"
 "syscall"
 "testing"
 "time"
 "unsafe"

 "winbot/nativeissuer/internal/jobguard"
)

func marker(t *testing.T, path string) string {
 t.Helper()
 for i:=0;i<500;i++ {
  b,e:=os.ReadFile(path)
  if e==nil && len(b)>0 {return string(b)}
  time.Sleep(25*time.Millisecond)
 }
 t.Fatal("missing "+filepath.Base(path))
 return ""
}

func frame(c net.Conn, value any) error {
 var n uint32
 if err:=binary.Read(c,binary.BigEndian,&n);err!=nil {return err}
 if n==0 || n>1048576 {return fmt.Errorf("frame length rejected")}
 b:=make([]byte,n)
 if _,err:=io.ReadFull(c,b);err!=nil {return err}
 return json.Unmarshal(b,value)
}

// Inspect only a handle already matched to the synthetic form's live PID.
// The observer is restricted to loopback, read-only and no discovery.
func checkSelectors(t *testing.T, hwnd uintptr) {
 t.Helper()
 listener,e:=net.Listen("tcp4","127.0.0.1:0")
 if e!=nil {t.Fatal(e)}
 addr:=listener.Addr().String()
 _,port,_:=net.SplitHostPort(addr)
 listener.Close()
 tool,e:=jobguard.Prepare(os.Getenv("OBSERVER_FIXTURE"),"--no-config","--headless","--read-only","--no-clipboard","--bind","127.0.0.1","--ipv4","--no-discovery","--no-mdns","--port",port)
 if e!=nil {t.Fatal(e)}
 defer func(){if e:=tool.Stop();e!=nil {t.Error(e)}}()
 if e=tool.Resume();e!=nil {t.Fatal(e)}
 var c net.Conn
 for i:=0;i<100;i++ {
  c,e=net.DialTimeout("tcp4",addr,100*time.Millisecond)
  if e==nil {break}
  time.Sleep(100*time.Millisecond)
 }
 if e!=nil {t.Fatal("observer did not become ready")}
 defer c.Close()
 c.SetDeadline(time.Now().Add(5*time.Second))
 var hello map[string]any
 if err:=frame(c,&hello);err!=nil {t.Fatal("observer greeting",err)}
 if _,challenge:=hello["nonce"];challenge || hello["type"]!="hello" || hello["version"]!="0.3.0" {t.Fatal("unsupported observer greeting")}
 payload,_:=json.Marshal(map[string]any{"method":"ui.inspect","id":"owned-form","params":map[string]string{"hwnd":fmt.Sprintf("0x%X",hwnd),"protocol_version":"0.3.0"}})
 if err:=binary.Write(c,binary.BigEndian,uint32(len(payload)));err!=nil {t.Fatal(err)}
 if n,err:=c.Write(payload);err!=nil || n!=len(payload) {t.Fatal("request incomplete")}
 var msg struct{ ID string; OK bool; Error struct{Code,Message string}; Result []struct{ AutomationID string `json:"automation_id"` } }
 if err:=frame(c,&msg);err!=nil {t.Fatal("observer response",err)}
 t.Logf("response ok=%t correlated=%t empty_id=%t element_count=%d",msg.OK,msg.ID=="owned-form",msg.ID=="",len(msg.Result))
 if !msg.OK {
  reason:="unclassified"
  switch msg.Error.Code {
  case "E_ACCESS_DENIED","E_PROTOCOL_VERSION","E_UNAUTHORIZED","E_BAD_REQUEST","E_BAD_METHOD","E_TOO_MANY_SESSIONS": reason=msg.Error.Code
  }
  t.Fatalf("observer refusal=%s requires_uia=%t",reason,msg.Error.Message=="method requires capability: uia")
 }
 counts:=map[string]int{}
 for _,v:=range msg.Result { counts[v.AutomationID]++ }
 if counts["editor"]!=1 || counts["save"]!=1 {t.Fatalf("selector evidence incomplete, elements=%d editor=%d save=%d",len(msg.Result),counts["editor"],counts["save"])}
 t.Log("payload contains both owned controls")
 if msg.ID!="owned-form" || !msg.OK {t.Fatal("inspection refused or mismatched")}
}

// Bind the disposable test policy to the current process logon and the
// default interactive desktop. No token, SID or logon value is logged.
func localDesktop(t *testing.T, session uint32) desktop {
 t.Helper()
 var tok syscall.Token
 current,e:=syscall.GetCurrentProcess()
 if e!=nil {t.Fatal(e)}
 if e=syscall.OpenProcessToken(current,syscall.TOKEN_QUERY,&tok); e!=nil {t.Fatal(e)}
 defer tok.Close()
 var stats [16]uint64
 var size uint32
 if e=syscall.GetTokenInformation(tok,syscall.TokenStatistics,(*byte)(unsafe.Pointer(&stats)),uint32(unsafe.Sizeof(stats)),&size);e!=nil || size<16 {t.Fatalf("missing logon statistics size=%d error=%v",size,e)}
 auth:=stats[1]
 if auth==0 {t.Fatal("missing logon identity")}
 ui:=syscall.NewLazyDLL("user32.dll")
 handle,_,_:=ui.NewProc("OpenInputDesktop").Call(0,0,1)
 if handle==0 {t.Fatal("no input desktop")}
 defer ui.NewProc("CloseDesktop").Call(handle)
 var name [128]uint16
 ok,_,_:=ui.NewProc("GetUserObjectInformationW").Call(handle,2,uintptr(unsafe.Pointer(&name)),unsafe.Sizeof(name),uintptr(unsafe.Pointer(&size)))
 if ok==0 || !strings.EqualFold(syscall.UTF16ToString(name[:]),"default") {t.Fatal("non-default desktop")}
 active,_,_:=syscall.NewLazyDLL("kernel32.dll").NewProc("WTSGetActiveConsoleSessionId").Call()
 if uint32(active)!=session || session==0xffffffff {t.Fatal("not active console")}
 return desktop{session:session,logon:fmt.Sprint(auth),active:true,inputDefault:true}
}

// Pin both files throughout this disposable exercise. This proves sharing
// constraints on the opened files, not custody of the enclosing directories.
func pinFixture(t *testing.T, name string) *os.File {
 t.Helper()
 ptr,err:=syscall.UTF16PtrFromString(name)
 if err!=nil {t.Fatal(err)}
 h,err:=syscall.CreateFile(ptr,syscall.GENERIC_READ,syscall.FILE_SHARE_READ,nil,syscall.OPEN_EXISTING,syscall.FILE_ATTRIBUTE_NORMAL,0)
 if err!=nil {t.Fatal("file pin",err)}
 return os.NewFile(uintptr(h),name)
}

func measureFixture(t *testing.T, exe,script *os.File,args []string) [32]byte {
 t.Helper()
 hash:=sha256.New()
 header,err:=json.Marshal([]any{"desktop-test/1",exe.Name(),script.Name(),args})
 if err!=nil {t.Fatal(err)}
 hash.Write(header)
 for _,file:=range []*os.File{exe,script}{
  if _,err:=file.Seek(0,0);err!=nil {t.Fatal(err)}
  sum:=sha256.New()
  if n,err:=io.Copy(sum,file);err!=nil || n==0 {t.Fatal("cannot measure file")}
  hash.Write(sum.Sum(nil))
 }
 return [32]byte(hash.Sum(nil))
}

func TestFixturePinLifetime(t *testing.T){
 name:=filepath.Join(t.TempDir(),"input")
 if err:=os.WriteFile(name,[]byte("fixture"),0600);err!=nil {t.Fatal(err)}
 pin:=pinFixture(t,name)
 defer pin.Close()
 if w,err:=os.OpenFile(name,os.O_WRONLY,0);err==nil {w.Close();t.Fatal("write allowed during custody")}
 if err:=os.Rename(name,name+".moved");err==nil {t.Fatal("rename allowed during custody")}
 if err:=pin.Close();err!=nil {t.Fatal(err)}
 if err:=os.WriteFile(name,[]byte("released"),0600);err!=nil {t.Fatal("pin leaked")}
}

func TestOwnedDesktopPreemption(t *testing.T) { exerciseDesktop(t,false) }

func exerciseDesktop(t *testing.T, observer bool, probes ...func(*testing.T,uintptr,uint32)) {
 runtime.LockOSThread()
 defer runtime.UnlockOSThread()
 dir:=t.TempDir()
 t.Setenv("RUNNER_TEMP",dir)
 t.Setenv("APPDATA",dir)
 var session uint32
 getSession:=syscall.NewLazyDLL("kernel32.dll").NewProc("ProcessIdToSessionId")
 ok,_,_:=getSession.Call(uintptr(os.Getpid()),uintptr(unsafe.Pointer(&session)))
 if ok==0 || session==0 {t.Fatal("interactive session required")}
 // Only the test fixture owns both ephemeral signing keys.
 d:=localDesktop(t,session)
 script,e:=filepath.Abs("internal/roundtrip.ps1")
 if e!=nil {t.Fatal(e)}
 receipt:=filepath.Join(dir,"receipt")
 exe:=filepath.Join(os.Getenv("SystemRoot"),"System32","WindowsPowerShell","v1.0","powershell.exe")
 exePin:=pinFixture(t,exe)
 defer exePin.Close()
 scriptPin:=pinFixture(t,script)
 defer scriptPin.Close()
 args:=[]string{"-STA","-NoProfile","-File",script,"-Receipt",receipt,"-HoldOpen"}
 digest:=measureFixture(t,exePin,scriptPin,args)
 a,r,ownerProof,callerProof:=gateCase(t,func()(desktop,error){
  current:=localDesktop(t,session)
  if current!=d {return desktop{},ErrDenied}
  return current,nil
 },func()(controlledWorker,[32]byte,error){
  measured:=measureFixture(t,exePin,scriptPin,args)
  w,err:=jobguard.Prepare(exe,args...)
  if err!=nil {return nil,[32]byte{},err}
  return w,measured,nil
 },digest)
 if e=a.Admit(r,ownerProof,callerProof);e!=nil {t.Fatal(e)}
 defer a.StopNow()
 folder:=marker(t,receipt)
 expected,err:=os.Stat(dir)
 actual,parentErr:=os.Stat(filepath.Dir(folder))
 if err!=nil || parentErr!=nil || !os.SameFile(expected,actual) {t.Fatal("foreign directory identity")}
 info,statErr:=os.Lstat(folder)
 if statErr!=nil || !info.IsDir() || info.Mode()&os.ModeSymlink!=0 {t.Fatal("invalid fixture directory")}
 pid,e:=strconv.ParseUint(marker(t,filepath.Join(folder,"ready")),10,32)
 if e!=nil || pid==0 {t.Fatal("bad form pid")}
 process,e:=syscall.OpenProcess(0x101000,false,uint32(pid))
 if e!=nil {t.Fatal(e)}
 defer syscall.CloseHandle(process)
 var formSession uint32
 ok,_,_=getSession.Call(uintptr(pid),uintptr(unsafe.Pointer(&formSession)))
 if ok==0 || formSession!=session {t.Fatal("session mismatch")}
 ui:=syscall.NewLazyDLL("user32.dll")
 title,_:=syscall.UTF16PtrFromString("Round trip")
 hwnd,_,_:=ui.NewProc("FindWindowW").Call(0,uintptr(unsafe.Pointer(title)))
 var owner uint32
 ui.NewProc("GetWindowThreadProcessId").Call(hwnd,uintptr(unsafe.Pointer(&owner)))
 if hwnd==0 || owner!=uint32(pid) {t.Fatal("wrong owner")}
 file:=filepath.Join(folder,"result.txt")
 before:=marker(t,file)
 if !strings.HasPrefix(before,"ไทย-") {t.Fatal("saved outcome missing")}
 if a.refresh()!=nil {t.Fatal("desktop changed")}
 if !a.Snapshot().LeaseActive {t.Fatal("desktop changed")}
 if observer {checkSelectors(t,hwnd)}
 for _,probe:=range probes {probe(t,hwnd,uint32(pid))}
 if s,e:=syscall.WaitForSingleObject(process,0);s!=258 || e!=nil {t.Fatal("target exited early")}
 a.HumanActivity()
 if s:=a.Snapshot();s.WorkerAttached || s.DrainUnknown || s.LeaseActive || !s.StopRequested {t.Fatal("human preemption failed")}
 if s,e:=syscall.WaitForSingleObject(process,0);s!=0 || e!=nil {t.Fatal("owned form survived")}
 e=a.Admit(r,ownerProof,callerProof)
 denied(t,e)
 time.Sleep(500*time.Millisecond)
 if marker(t,file)!=before {t.Fatal("late effect")}
}
