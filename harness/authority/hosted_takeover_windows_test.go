//go:build qualification && hostedtakeover && amd64

package nativeissuer

import (
 "context"
 "crypto/ed25519"
 "crypto/rand"
 "crypto/sha256"
 "os"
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
