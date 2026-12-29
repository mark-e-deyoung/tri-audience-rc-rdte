package nativeissuer

import (
 "crypto/ed25519"
 "crypto/rand"
 "errors"
 "sync"
 "sync/atomic"
 "testing"
 "time"
)

func signedCase(t *testing.T, d desktop, digest [32]byte) (*Authority,intent,[]byte,[]byte) {
 t.Helper()
 owner,signer,err:=ed25519.GenerateKey(rand.Reader)
 if err!=nil {t.Fatal(err)}
 actor,caller,err:=ed25519.GenerateKey(rand.Reader)
 if err!=nil {t.Fatal(err)}
 a,err:=newPolicyAuthority(workloadPolicy{owner:[32]byte(owner),workload:digest})
 if err!=nil {t.Fatal(err)}
 a.observeOS(d)
 i,err:=a.challenge([32]byte(actor),Automation,time.Minute)
 if err!=nil {t.Fatal(err)}
 return a,i,ed25519.Sign(signer,i.message(1)),ed25519.Sign(caller,i.message(2))
}

func testDesktop() desktop {
 return desktop{session:1,logon:"owned",active:true,inputDefault:true}
}

func TestSignedWorkloadDenials(t *testing.T) {
 for _,name:=range []string{"owner","caller","swapped","wrong-workload","wrong-role","changed-time","session","stop","expired","human","missing","local-boolean","restart"} {
  t.Run(name,func(t *testing.T){
   d:=testDesktop()
   a,i,o,c:=signedCase(t,d,[32]byte{1})
   digest:=i.workload
   switch name {
   case "owner":o[0]^=1
   case "caller":c[0]^=1
   case "swapped":o,c=c,o
   case "wrong-workload":digest[0]++
   case "wrong-role":i.kind=Agent
   case "changed-time":i.expires=i.expires.Add(time.Second)
   case "session":d.session++;a.observeOS(d)
   case "stop":a.StopNow()
   case "expired":a.now=func()time.Time{return i.expires}
   case "human":a.HumanActivity()
   case "missing":o=nil
   case "local-boolean":
    _,err:=a.approveLocal(localConsent{actor:"caller",kind:Automation,desktop:d,approved:true},time.Minute)
    if !errors.Is(err,ErrDenied) {t.Fatal("local boolean admitted")}
   case "restart":a,_=newPolicyAuthority(a.policy);a.observeOS(d)
   }
   w:=new(admissionProbe)
   if !errors.Is(a.admitSigned(i,o,c,digest,w),ErrDenied) || w.starts!=0 || w.stops!=1 {t.Fatal("denial failed")}
  })
 }
}

func TestSignedWorkloadConcurrentReplay(t *testing.T) {
 a,i,o,c:=signedCase(t,testDesktop(),[32]byte{1})
 var group sync.WaitGroup
 var accepted atomic.Int32
 for k:=0;k<32;k++ {
  group.Add(1)
  go func(){
   defer group.Done()
   w:=new(admissionProbe)
   if e:=a.admitSigned(i,o,c,i.workload,w);e==nil {accepted.Add(1)} else if !errors.Is(e,ErrDenied)||w.starts!=0||w.stops!=1 {t.Error("bad duplicate result")}
  }()
 }
 group.Wait()
 if accepted.Load()!=1 {t.Fatal("expected exactly one grant")}
 a.HumanActivity()
 if a.Snapshot().LeaseActive {t.Fatal("lease survived")}
 if a.admitSigned(i,o,c,i.workload,new(admissionProbe))==nil {t.Fatal("replay after stop")}
}

func TestSignedWorkloadUnknownDrain(t *testing.T) {
 a,i,o,c:=signedCase(t,testDesktop(),[32]byte{1})
 if err:=a.admitSigned(i,o,c,i.workload,&admissionProbe{failStop:true});err!=nil {t.Fatal(err)}
 a.StopNow()
 if !a.Snapshot().DrainUnknown {t.Fatal("unknown lost")}
 if _,err:=a.challenge(i.actor,Automation,time.Minute);err==nil {t.Fatal("quarantine failed")}
}

func gateCase(t *testing.T,observe func()(desktop,error),prepare func()(controlledWorker,[32]byte,error),digest [32]byte) (*Gate,GrantRequest,[]byte,[]byte) {
 t.Helper()
 owner,key,e:=ed25519.GenerateKey(rand.Reader)
 if e!=nil {t.Fatal(e)}
 actor,client,e:=ed25519.GenerateKey(rand.Reader)
 if e!=nil {t.Fatal(e)}
 g,e:=newGate(workloadPolicy{owner:[32]byte(owner),workload:digest},observe,prepare)
 if e!=nil {t.Fatal(e)}
 r,e:=g.Request([32]byte(actor),Automation,time.Minute)
 if e!=nil {t.Fatal(e)}
 return g,r,ed25519.Sign(key,r.OwnerMessage()),ed25519.Sign(client,r.CallerMessage())
}

func TestGateStopDuringPreparation(t *testing.T) {
 entered,release:=make(chan struct{}),make(chan struct{})
 w:=new(admissionProbe)
 digest:=[32]byte{9}
 g,r,o,c:=gateCase(t,func()(desktop,error){return testDesktop(),nil},func()(controlledWorker,[32]byte,error){
  close(entered);<-release;return w,digest,nil
 },digest)
 result:=make(chan error,1)
 go func(){result<-g.Admit(r,o,c)}()
 select {case <-entered:case <-time.After(3*time.Second):t.Fatal("preparation not entered")}
 if !g.Snapshot().Preparing {close(release);t.Fatal("preparation not observable")}
 g.HumanActivity()
 close(release)
 if !errors.Is(<-result,ErrDenied) || w.starts!=0 || w.stops!=1 {t.Fatal("stale worker survived")}
 if g.Snapshot().Preparing {t.Fatal("preparation remained active")}
}

func TestGateRefusalBeforePreparation(t *testing.T) {
 digest:=[32]byte{7}
 g,r,o,c:=gateCase(t,func()(desktop,error){return testDesktop(),nil},func()(controlledWorker,[32]byte,error){
  t.Fatal("unexpected preparation");return nil,digest,nil
 },digest)
 if g.Admit(r,o,nil)==nil || g.Admit(r,c,o)==nil {t.Fatal("invalid signature accepted")}
 g.StopNow()
 if g.Admit(r,o,c)==nil {t.Fatal("stale approval accepted")}
}

func TestGateMonitorLoss(t *testing.T) {
 var lost atomic.Bool
 w:=new(admissionProbe)
 digest:=[32]byte{9}
 g,r,o,c:=gateCase(t,func()(desktop,error){
  if lost.Load(){return desktop{},ErrDenied}
  return testDesktop(),nil
 },func()(controlledWorker,[32]byte,error){return w,digest,nil},digest)
 if e:=g.Admit(r,o,c);e!=nil {t.Fatal(e)}
 result:=make(chan error,1)
 done:=make(chan struct{})
 defer close(done)
 go func(){result<-g.Watch(done)}()
 lost.Store(true)
 select {
 case err:=<-result:
  if !errors.Is(err,ErrDenied)||g.Snapshot().LeaseActive||w.stops!=1 {t.Fatal("monitor did not revoke")}
 case <-time.After(3*time.Second):t.Fatal("monitor timeout")
 }
}

func TestGateTerminalMonitor(t *testing.T) {
 digest:=[32]byte{17}
 g,r,o,c:=gateCase(t,func()(desktop,error){return testDesktop(),nil},func()(controlledWorker,[32]byte,error){
  t.Fatal("preparation after monitor exit");return nil,digest,nil
 },digest)
 done:=make(chan struct{})
 close(done)
 if err:=g.Watch(done);err!=nil {t.Fatal(err)}
 if s:=g.Snapshot();!s.MonitorEnded || s.SessionBound || !s.StopRequested {t.Fatal("terminal witness missing")}
 if _,err:=g.Request(r.grant.actor,Automation,time.Minute);err==nil {t.Fatal("unmonitored regrant")}
 if g.Admit(r,o,c)==nil {t.Fatal("old grant survived")}
}

func TestGateMismatchConsumesGrant(t *testing.T) {
 digest:=[32]byte{21}
 calls:=0
 w:=new(admissionProbe)
 g,r,o,c:=gateCase(t,func()(desktop,error){return testDesktop(),nil},func()(controlledWorker,[32]byte,error){
  calls++
  if calls==1{return w,[32]byte{22},nil}
  return new(admissionProbe),digest,nil
 },digest)
 defer g.StopNow()
 if !errors.Is(g.Admit(r,o,c),ErrDenied) || w.stops!=1 || w.starts!=0 {t.Fatal("mismatch not drained")}
 if !errors.Is(g.Admit(r,o,c),ErrDenied) || calls!=1 {t.Fatal("reused rejected grant")}
 if _,err:=g.Request(r.grant.actor,Automation,time.Minute);err!=nil {t.Fatal("fresh challenge blocked")}
}
