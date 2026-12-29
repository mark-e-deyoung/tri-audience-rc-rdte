//go:build qualification && windows

package nativeissuer

import (
 "context"
 "crypto/ed25519"
 "crypto/rand"
 "errors"
 "os"
 "os/exec"
 "path/filepath"
 "testing"
 "time"

 "winbot/nativeissuer/internal/jobguard"
)

// The disposable sink is deliberately separate from the reservation. A
// recovered reservation alone cannot distinguish the two interruption points.
func TestProcessLossReservation(t *testing.T) {
 if mode:=os.Getenv("TEST_RESERVATION_CHILD");mode!="" {
  if mode!="before" && mode!="after" {t.Fatal("child mode")}
  path:=filepath.Join(os.Getenv("TEST_RESERVATION_DIR"),"history")
  j,e:=loadFence(path,false)
  if e!=nil {t.Fatal(e)}
  defer j.close()
  if e=j.reserve("synthetic-one");e!=nil {t.Fatal(e)}
  if mode=="after" {
   if e=os.WriteFile(path+".effect",[]byte("once"),0600);e!=nil {t.Fatal(e)}
  }
  if e=os.WriteFile(path+".ready",[]byte("reserved"),0600);e!=nil {t.Fatal(e)}
  time.Sleep(20*time.Second)
  t.Fatal("owner not interrupted")
 }
 for _,mode:=range []string{"before","after"} {
  t.Run(mode,func(t *testing.T){
   dir:=t.TempDir()
   path:=filepath.Join(dir,"history")
   if e:=os.WriteFile(path,nil,0600);e!=nil {t.Fatal(e)}
   cmd:=exec.Command(os.Args[0],"-test.run=^TestProcessLossReservation$","-test.timeout=30s")
   cmd.Env=append(os.Environ(),"TEST_RESERVATION_CHILD="+mode,"TEST_RESERVATION_DIR="+dir)
   if e:=cmd.Start();e!=nil {t.Fatal(e)}
   defer func(){if cmd.ProcessState==nil {cmd.Process.Kill();cmd.Wait()}}()
   if marker(t,path+".ready")!="reserved" {t.Fatal("child readiness")}
   if other,e:=loadFence(path,false);e==nil || other!=nil {t.Fatal("second process admitted")}
   if e:=cmd.Process.Kill();e!=nil {t.Fatal(e)}
   if cmd.Wait()==nil {t.Fatal("expected abrupt exit")}
   j,e:=loadFence(path,false)
   if e!=nil {t.Fatal("history did not reopen")}
   defer j.close()
   if !errors.Is(j.reserve("synthetic-one"),ErrDenied){t.Fatal("replayed operation")}
   b,err:=os.ReadFile(path+".effect")
   if mode=="before" && !os.IsNotExist(err) {t.Fatal("unexpected effect")}
   if mode=="after" && (err!=nil || string(b)!="once") {t.Fatal("missing independent effect")}
   if e=j.reserve("synthetic-two");e!=nil {t.Fatal("distinct operation blocked")}
   t.Log("recovered exclusive history, same operation refused, separate effect checked")
  })
 }
}

// A callback failure after reservation must still consume the operation.
// This is an independent signed controller exercise with no external action.
func TestReservedPreparationFailure(t *testing.T) {
 path:=filepath.Join(t.TempDir(),"history")
 if err:=os.WriteFile(path,nil,0600);err!=nil {t.Fatal(err)}
 owner,signer,err:=ed25519.GenerateKey(rand.Reader)
 if err!=nil {t.Fatal(err)}
 caller,key,err:=ed25519.GenerateKey(rand.Reader)
 if err!=nil {t.Fatal(err)}
 calls:=0
 for i:=0;i<2;i++ {
  r,e:=openReservedController(context.Background(),path,[32]byte(owner),[32]byte{11},[32]byte{13},
   func()(*jobguard.Worker,[32]byte,error){calls++;return nil,[32]byte{},ErrDenied})
  if e!=nil {t.Fatal(e)}
  req,e:=r.controller.Request([32]byte(caller),Automation,time.Minute)
  if e!=nil {r.close();t.Fatal(e)}
  result:=r.controller.Admit(req,ed25519.Sign(signer,req.OwnerMessage()),ed25519.Sign(key,req.CallerMessage()))
  if e=r.close();e!=nil {t.Fatal(e)}
  if !errors.Is(result,ErrDenied) || calls!=1 {t.Fatal("failed preparation replayed")}
 }
}

func TestHistoryRecordBoundaries(t *testing.T) {
 path:=filepath.Join(t.TempDir(),"history")
 j,e:=openDurableFence(path)
 if e!=nil {t.Fatal(e)}
 if e=j.reserve("test");e!=nil {t.Fatal(e)}
 if e=j.close();e!=nil {t.Fatal(e)}
 record,e:=os.ReadFile(path)
 if e!=nil || len(record)!=durableFenceLineSize {t.Fatal("missing record")}
 bad:=append([]byte{},record...)
 if bad[0]=='a' {bad[0]='b'} else {bad[0]='a'}
 for _,payload:=range [][]byte{bad,record[:len(record)-1],append(append([]byte{},record...),record...),append(append([]byte{},record...),'x'),make([]byte,1<<20)} {
  if err:=os.WriteFile(path,payload,0600);err!=nil {t.Fatal(err)}
  if got,err:=loadFence(path,false);got!=nil || !errors.Is(err,ErrDenied){t.Fatal("invalid record accepted")}
 }
}
