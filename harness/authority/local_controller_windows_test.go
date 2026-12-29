//go:build qualification

package nativeissuer

import (
    "context"
    "crypto/ed25519"
    "crypto/rand"
    "crypto/sha256"
    "os"
    "path/filepath"
    "testing"
    "time"

    "winbot/nativeissuer/internal/jobguard"
)

func TestLocalControllerCustody(t *testing.T) {
    owner,key,e:=ed25519.GenerateKey(rand.Reader)
    if e!=nil {t.Fatal(e)}
    actor,caller,e:=ed25519.GenerateKey(rand.Reader)
    if e!=nil {t.Fatal(e)}
    exe:=os.Getenv("GUARD_FIXTURE")
    if !filepath.IsAbs(exe){t.Fatal("missing fixture")}
    pin:=pinFixture(t,exe)
    defer pin.Close()
    b,e:=os.ReadFile(exe)
    if e!=nil {t.Fatal(e)}
    dir:=t.TempDir()
    measure:=func(bytes []byte)[32]byte{
        return sha256.Sum256(append([]byte("disposable/1\x00"+exe+"\x00worker\x00"+dir+"\x00"),bytes...))
    }
    digest:=measure(b)
    ctx,cancel:=context.WithCancel(context.Background())
    defer cancel()
    c,e:=NewLocalController(ctx,[32]byte(owner),digest,func()(*jobguard.Worker,[32]byte,error){
        now,err:=os.ReadFile(exe)
        if err!=nil{return nil,[32]byte{},err}
        w,e:=jobguard.Prepare(exe,"worker",dir)
        return w,measure(now),e
    })
    if e!=nil {t.Fatal(e)}
    defer c.Close()
    r,e:=c.Request([32]byte(actor),Automation,30*time.Second)
    if e!=nil {t.Fatal(e)}
    a:=ed25519.Sign(key,r.OwnerMessage())
    p:=ed25519.Sign(caller,r.CallerMessage())
    if c.Admit(r,p,a)==nil {t.Fatal("reversed approvals")}
    if e=c.Admit(r,a,p);e!=nil {t.Fatal(e)}
    for j:=0;j<300;j++ {
        if _,e=os.Stat(filepath.Join(dir,"armed"));e==nil {break}
        time.Sleep(10*time.Millisecond)
    }
    if e!=nil {t.Fatal("no descendant marker")}
    cancel()
    select {case <-c.stopped:case <-time.After(4*time.Second):t.Fatal("monitor stuck")}
    if e=c.Close();e!=nil {t.Fatal(e)}
    if !c.Snapshot().MonitorEnded || c.Snapshot().DrainUnknown || c.Snapshot().LeaseActive || c.Admit(r,a,p)==nil {t.Fatal("admission after close")}
    time.Sleep(1100*time.Millisecond)
    if _,e=os.Stat(filepath.Join(dir,"late"));!os.IsNotExist(e){t.Fatal("late effect or unknown")}
}

func TestControllerActivityVeto(t *testing.T) {
    d,err:=controllerDesktop()
    if err!=nil || !d.active || !d.inputDefault {t.Fatal("missing local console observation")}
    digest:=[32]byte{42}
    w:=new(admissionProbe)
    g,r,o,c:=gateCase(t,func()(desktop,error){return d,nil},func()(controlledWorker,[32]byte,error){return w,digest,nil},digest)
    defer g.StopNow()
    if err:=g.Admit(r,o,c);err!=nil {t.Fatal(err)}
    d.inputTick++ // deterministic decision test only, never inject system input
    if err:=g.refresh();err!=nil {t.Fatal(err)}
    if s:=g.Snapshot();s.LeaseActive || s.WorkerAttached || !s.StopRequested || w.stops!=1 {t.Fatal("input change not honored")}
    if g.Admit(r,o,c)==nil {t.Fatal("stale authorization")}
}

func TestControllerActivityDuringPreparation(t *testing.T) {
    d:=testDesktop()
    d.inputTick=^uint32(0)
    w:=new(admissionProbe)
    digest:=[32]byte{43}
    g,r,o,c:=gateCase(t,func()(desktop,error){return d,nil},func()(controlledWorker,[32]byte,error){
        d.inputTick=0
        return w,digest,nil
    },digest)
    defer g.StopNow()
    if g.Admit(r,o,c)==nil || w.starts!=0 || w.stops!=1 {t.Fatal("tick wrap did not fence preparation")}
}
