//go:build qualification && hostedtakeover && amd64

package nativeissuer

import (
 "context"
 "crypto/ed25519"
 "crypto/rand"
 "crypto/sha256"
 "os"
 "io"
 "os/exec"
 "strconv"
 "errors"
 "sync"
 "path/filepath"
 "syscall"
 "testing"
 "time"
 "unsafe"

 "winbot/nativeissuer/internal/jobguard"
)

// No keys, clicks, user data or workstation use. One relative mouse step
// on a disposable hosted console tests the OS signal, not human identity.
func TestHostedSessionHandoff(t *testing.T) {
 if os.Getenv("GITHUB_ACTIONS")!="true" || os.Getenv("RUNNER_ENVIRONMENT")!="github-hosted" ||
  os.Getenv("GITHUB_REPOSITORY")!="mark-e-deyoung/tri-audience-rc-rdte" ||
  os.Getenv("GITHUB_EVENT_NAME")!="push" || os.Getenv("DISPOSABLE_CONSOLE")!="enabled" {t.Fatal("hosted console only")}
 owner,signer,e:=ed25519.GenerateKey(rand.Reader)
 if e!=nil {t.Fatal(e)}
 exe:=os.Getenv("GUARD_FIXTURE")
 if !filepath.IsAbs(exe){t.Fatal("missing fixture")}
 pin:=pinFixture(t,exe)
 defer pin.Close()
 dir:=t.TempDir()
 measure:=func()[32]byte{
  b,err:=os.ReadFile(exe)
  if err!=nil {t.Fatal(err)}
  return sha256.Sum256(append([]byte("disposable/1\x00"+exe+"\x00worker\x00"+dir+"\x00"),b...))
 }
 c,e:=NewLocalController(context.Background(),[32]byte(owner),measure(),func()(*jobguard.Worker,[32]byte,error){
  digest:=measure()
  w,err:=jobguard.Prepare(exe,"worker",dir)
  return w,digest,err
 })
 if e!=nil {t.Fatal(e)}
 defer func(){if err:=c.Close();err!=nil {t.Error(err)}}()
 for round,kind:=range []PrincipalKind{Agent,Automation}{
  actor,key,err:=ed25519.GenerateKey(rand.Reader)
  if err!=nil {t.Fatal(err)}
  r,err:=c.Request([32]byte(actor),kind,30*time.Second)
  if err!=nil {t.Fatal(err)}
  a,b:=ed25519.Sign(signer,r.OwnerMessage()),ed25519.Sign(key,r.CallerMessage())
  if err=c.Admit(r,a,b);err!=nil {t.Fatal(err)}
  armed:=filepath.Join(dir,"armed")
  if marker(t,armed)!="armed" {t.Fatal("missing descendant")}
  before:=c.Snapshot()
  if !before.LeaseActive || !before.WorkerAttached {t.Fatal("early stop")}
  if round==0 {
   d,err:=controllerDesktop()
   if err!=nil {t.Fatal(err)}
   time.Sleep(35*time.Millisecond)
   type movement struct{ Kind,Pad uint32; X,Y int32; Data,Flags,Time,Padding uint32; Extra uintptr }
   m:=movement{X:1,Flags:1}
   start:=time.Now()
   sent,_,_:=syscall.NewLazyDLL("user32.dll").NewProc("SendInput").Call(1,uintptr(unsafe.Pointer(&m)),unsafe.Sizeof(m))
   if sent!=1 {t.Fatal("synthetic pointer event refused")}
   for time.Since(start)<800*time.Millisecond && c.Snapshot().LeaseActive {time.Sleep(5*time.Millisecond)}
   after,err:=controllerDesktop()
   if err!=nil || after.inputTick==d.inputTick {t.Fatal("OS activity change not observed")}
   d.inputTick=after.inputTick
   if d!=after {t.Fatal("desktop changed during exercise")}
   if c.Snapshot().LeaseActive || time.Since(start)>=800*time.Millisecond {t.Fatal("monitor missed fixture deadline")}
   t.Logf("OS tick changed and agent drained in %d ms",time.Since(start).Milliseconds())
  } else { c.StopNow() }
  s:=c.Snapshot()
  if s.LeaseActive || s.WorkerAttached || s.DrainUnknown || s.MonitorEnded || !s.StopRequested || s.Epoch<=before.Epoch {t.Fatal("unconfirmed stop")}
  if c.Admit(r,a,b)==nil {t.Fatal("replayed grant")}
  time.Sleep(1100*time.Millisecond)
  if _,err:=os.Stat(filepath.Join(dir,"late"));!os.IsNotExist(err){t.Fatal("late child effect or unknown")}
  if err:=os.Remove(armed);err!=nil {t.Fatal(err)}
  t.Logf("round=%d stale grant refused and no late effect",round+1)
 }
}

func TestHostedCloseWhileSuspended(t *testing.T) {
 owner,signer,err:=ed25519.GenerateKey(rand.Reader)
 if err!=nil {t.Fatal(err)}
 caller,key,err:=ed25519.GenerateKey(rand.Reader)
 if err!=nil {t.Fatal(err)}
 exe:=os.Getenv("GUARD_FIXTURE")
 if !filepath.IsAbs(exe){t.Fatal("missing disposable worker")}
 pin:=pinFixture(t,exe)
 defer pin.Close()
 dir:=t.TempDir()
 data,err:=os.ReadFile(exe)
 if err!=nil {t.Fatal(err)}
 digest:=sha256.Sum256(append([]byte("disposable/1\x00"+exe+"\x00worker\x00"+dir+"\x00"),data...))
 suspended,release:=make(chan struct{}),make(chan struct{})
 var once sync.Once
 unblock:=func(){once.Do(func(){close(release)})}
 defer unblock()
 c,err:=NewLocalController(context.Background(),[32]byte(owner),digest,func()(*jobguard.Worker,[32]byte,error){
  w,e:=jobguard.Prepare(exe,"worker",dir)
  if e!=nil{return nil,[32]byte{},e}
  close(suspended)
  <-release
  return w,digest,nil
 })
 if err!=nil {t.Fatal(err)}
 defer c.Close()
 req,err:=c.Request([32]byte(caller),Agent,time.Minute)
 if err!=nil {t.Fatal(err)}
 a,b:=ed25519.Sign(signer,req.OwnerMessage()),ed25519.Sign(key,req.CallerMessage())
 result:=make(chan error,1)
 go func(){result<-c.Admit(req,a,b)}()
 select {
 case <-suspended:
 case err:=<-result:t.Fatal("premature return",err)
 case <-time.After(5*time.Second):t.Fatal("missing suspended worker")
 }
 if !c.Snapshot().Preparing {t.Fatal("pending custody invisible")}
 if err=c.Close();!errors.Is(err,ErrOutcomeUnknown){t.Fatal("unresolved worker treated as drained")}
 unblock()
 select {
 case err:=<-result:if !errors.Is(err,ErrDenied){t.Fatal("late admission was not denied",err)}
 case <-time.After(5*time.Second):t.Fatal("no terminal receipt")
 }
 if err=c.Close();err!=nil {t.Fatal("drain unconfirmed")}
 if s:=c.Snapshot();s.Preparing || s.DrainUnknown || s.LeaseActive || !s.MonitorEnded {t.Fatal("unresolved custody")}
 for _,name:=range []string{"started","armed","late"} {
  if _,e:=os.Stat(filepath.Join(dir,name));!os.IsNotExist(e){t.Fatal("unexpected effect or unknown")}
 }
 for i:=0;i<32;i++ {
  next,e:=NewLocalController(context.Background(),[32]byte(owner),digest,func()(*jobguard.Worker,[32]byte,error){
   t.Fatal("stale proof reached preparation");return nil,[32]byte{},ErrDenied
  })
  if e!=nil {t.Fatal(e)}
  if _,e=next.Request([32]byte(caller),Agent,time.Minute);e!=nil {next.Close();t.Fatal(e)}
  if next.Admit(req,a,b)==nil {next.Close();t.Fatal("old grant admitted on restart")}
  if next.Close()!=nil || !next.Snapshot().MonitorEnded {t.Fatal("monitor survived close")}
 }
 t.Log("suspended close quarantined, drained with no start, 32 fresh monitors rejected previous proof")
}

// Model two independent stdio owners. Only the exact synthetic supervisor
// created below can be interrupted. Never terminate by name or by PID.
func TestHostedOwnerLifetime(t *testing.T) {
 if dir:=os.Getenv("DISPOSABLE_OWNER_DIR");dir!="" {
  if os.Getenv("RUNNER_ENVIRONMENT")!="github-hosted" || os.Getenv("DISPOSABLE_CONSOLE")!="enabled" {t.Fatal("hosted only")}
  exe:=os.Getenv("GUARD_FIXTURE")
  pin:=pinFixture(t,exe)
  defer pin.Close()
  data,e:=os.ReadFile(exe)
  if e!=nil {t.Fatal(e)}
  digest:=sha256.Sum256(append([]byte("disposable/1\x00"+exe+"\x00worker\x00"+dir+"\x00"),data...))
  owner,signer,e:=ed25519.GenerateKey(rand.Reader)
  if e!=nil {t.Fatal(e)}
  caller,key,e:=ed25519.GenerateKey(rand.Reader)
  if e!=nil {t.Fatal(e)}
  c,e:=NewLocalController(context.Background(),[32]byte(owner),digest,func()(*jobguard.Worker,[32]byte,error){
   w,err:=jobguard.Prepare(exe,"worker",dir)
   return w,digest,err
  })
  if e!=nil {t.Fatal(e)}
  defer c.Close()
  req,e:=c.Request([32]byte(caller),Agent,time.Minute)
  if e!=nil {t.Fatal(e)}
  if e=c.Admit(req,ed25519.Sign(signer,req.OwnerMessage()),ed25519.Sign(key,req.CallerMessage()));e!=nil {t.Fatal(e)}
  var buf [1]byte
  if n,err:=os.Stdin.Read(buf[:]);n!=0 || err!=io.EOF {t.Fatal("expected EOF")}
  if e=c.Close();e!=nil {t.Fatal("failed clean drain")}
  return
 }
 type ownerCase struct {dir string; cmd *exec.Cmd; input io.WriteCloser; leaf syscall.Handle}
 var owners [2]ownerCase
 for i:=range owners {
  o:=&owners[i]
  o.dir=t.TempDir()
  o.cmd=exec.Command(os.Args[0],"-test.run=^TestHostedOwnerLifetime$","-test.timeout=15s")
  o.cmd.Env=append(os.Environ(),"DISPOSABLE_OWNER_DIR="+o.dir)
  o.cmd.SysProcAttr=&syscall.SysProcAttr{CreationFlags:0x08000000}
  var e error
  o.input,e=o.cmd.StdinPipe()
  if e!=nil {t.Fatal(e)}
  if e=o.cmd.Start();e!=nil {t.Fatal(e)}
  defer func(){o.input.Close();if o.cmd.ProcessState==nil {o.cmd.Process.Kill();o.cmd.Wait()}}()
 }
 for i:=range owners {
  o:=&owners[i]
  if marker(t,filepath.Join(o.dir,"armed"))!="armed" {t.Fatal("child not armed")}
  pid,e:=strconv.ParseUint(marker(t,filepath.Join(o.dir,"pid")),10,32)
  if e!=nil || pid==0 {t.Fatal("invalid descendant")}
  o.leaf,e=syscall.OpenProcess(0x101000,false,uint32(pid))
  if e!=nil {t.Fatal(e)}
  defer syscall.CloseHandle(o.leaf)
  if s,err:=syscall.WaitForSingleObject(o.leaf,0);s!=258 || err!=nil {t.Fatal("not live")}
 }
 if owners[0].leaf==owners[1].leaf {t.Fatal("reused handle")}
 if e:=owners[0].cmd.Process.Kill();e!=nil {t.Fatal(e)}
 if owners[0].cmd.Wait()==nil {t.Fatal("expected interrupted owner")}
 if s,e:=syscall.WaitForSingleObject(owners[0].leaf,750);s!=0 || e!=nil {t.Fatal("orphan after owner loss")}
 if s,e:=syscall.WaitForSingleObject(owners[1].leaf,0);s!=258 || e!=nil {t.Fatal("independent owner interrupted")}
 if e:=owners[1].input.Close();e!=nil {t.Fatal(e)}
 if s,e:=syscall.WaitForSingleObject(owners[1].leaf,750);s!=0 || e!=nil {t.Fatal("orphan after EOF")}
 if e:=owners[1].cmd.Wait();e!=nil {t.Fatal("clean owner failed",e)}
 time.Sleep(1100*time.Millisecond)
 for _,o:=range owners {
  if _,e:=os.Stat(filepath.Join(o.dir,"late"));!os.IsNotExist(e){t.Fatal("late child effect or unknown")}
 }
 t.Log("two isolated signed owners, abrupt loss and EOF drained both descendants")
}
