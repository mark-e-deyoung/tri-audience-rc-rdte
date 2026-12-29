//go:build qualification && hostedtakeover && amd64

package nativeissuer

import (
 "context"
 "crypto/ed25519"
 "crypto/rand"
 "crypto/sha256"
 "os"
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
