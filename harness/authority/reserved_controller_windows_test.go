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

func TestReservedControllerRestart(t *testing.T) {
    owner,signer,err:=ed25519.GenerateKey(rand.Reader)
    if err!=nil {t.Fatal(err)}
    caller,key,err:=ed25519.GenerateKey(rand.Reader)
    if err!=nil {t.Fatal(err)}
    dir:=t.TempDir()
    path:=filepath.Join(dir,"reservations")
    exe:=os.Getenv("GUARD_FIXTURE")
    if !filepath.IsAbs(exe){t.Fatal("missing disposable worker")}
    pin:=pinFixture(t,exe)
    defer pin.Close()
    measure:=func()[32]byte{
        b,e:=os.ReadFile(exe)
        if e!=nil {t.Fatal(e)}
        return sha256.Sum256(append([]byte("test/1\x00"+exe+"\x00worker\x00"+dir+"\x00"),b...))
    }
    digest:=measure()
    operation:=[32]byte{37}
    attempts:=0
    open:=func()(*reservedController,error){
        return openReservedController(context.Background(),path,[32]byte(owner),operation,digest,
            func()(*jobguard.Worker,[32]byte,error){
                attempts++
                if attempts>1 {return nil,[32]byte{},ErrDenied}
                actual:=measure()
                w,e:=jobguard.Prepare(exe,"worker",dir)
                return w,actual,e
            })
    }
    if r,e:=open();r!=nil || e==nil {t.Fatal("missing history accepted")}
    if _,e:=os.Stat(path);!os.IsNotExist(e){t.Fatal("history silently created")}
    if e:=os.WriteFile(path,nil,0600);e!=nil {t.Fatal(e)}
    for run:=0;run<2;run++{
        func(){
            r,e:=open()
            if e!=nil {t.Fatal(e)}
            defer func(){if e:=r.close();e!=nil{t.Error(e)}}()
            c:=r.controller
            request,e:=c.Request([32]byte(caller),Agent,time.Minute)
            if e!=nil {t.Fatal(e)}
            a:=ed25519.Sign(signer,request.OwnerMessage())
            b:=ed25519.Sign(key,request.CallerMessage())
            if c.Admit(request,b,a)==nil || attempts!=run {t.Fatal("unapproved preparation")}
            e=c.Admit(request,a,b)
            if run==0 {
                if e!=nil || attempts!=1 {t.Fatal("first admission failed")}
                if marker(t,filepath.Join(dir,"armed"))!="armed" {t.Fatal("missing child")}
                c.StopNow()
            } else if e==nil || attempts!=1 || c.Snapshot().WorkerAttached {
                t.Fatal("fresh signatures repeated a reserved operation")
            }
        }()
    }
    time.Sleep(1100*time.Millisecond)
    if _,e:=os.Stat(filepath.Join(dir,"late"));!os.IsNotExist(e){t.Fatal("late effect")}
}

func TestReservedControllerRejectsCorruptHistory(t *testing.T) {
    path:=filepath.Join(t.TempDir(),"history")
    for _,data:=range []string{"torn","bad\n",string(make([]byte,130))}{
        if err:=os.WriteFile(path,[]byte(data),0600);err!=nil {t.Fatal(err)}
        if j,err:=loadFence(path,false);j!=nil || err==nil {t.Fatal("corrupt history admitted")}
    }
}
