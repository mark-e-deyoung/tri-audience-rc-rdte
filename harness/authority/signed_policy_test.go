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
