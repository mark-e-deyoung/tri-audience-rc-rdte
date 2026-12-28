//go:build qualification

package jobguard

import (
    "errors"
    "fmt"
    "os"
    "os/exec"
    "path/filepath"
    "strconv"
    "sync"
    "syscall"
    "testing"
    "time"
    "unsafe"
)

func fixture(t *testing.T) string {
    t.Helper()
    path := os.Getenv("GUARD_FIXTURE")
    if !filepath.IsAbs(path) { t.Fatal("missing disposable fixture") }
    return path
}

func absent(t *testing.T,dir,name string) {
    t.Helper()
    if _,err:=os.Stat(filepath.Join(dir,name)); !errors.Is(err,os.ErrNotExist) { t.Fatal("unexpected effect or unknown status",name,err) }
}

func waitFile(t *testing.T,dir,name string) string {
    t.Helper()
    for i:=0;i<1500;i++ {
        b,err:=os.ReadFile(filepath.Join(dir,name))
        if err==nil && len(b)>0 { return string(b) }
        time.Sleep(10*time.Millisecond)
    }
    t.Fatal("missing marker",name)
    return ""
}

func pin(t *testing.T,dir,name string) syscall.Handle {
    t.Helper()
    pid,err:=strconv.ParseUint(waitFile(t,dir,name),10,32)
    if err!=nil || pid==0 { t.Fatal("invalid pid") }
    h,err:=syscall.OpenProcess(0x101000,false,uint32(pid))
    if err!=nil { t.Fatal(err) }
    t.Cleanup(func(){syscall.CloseHandle(h)})
    if s,e:=syscall.WaitForSingleObject(h,0); e!=nil || s!=258 { t.Fatal("not live") }
    return h
}

func TestReject(t *testing.T) {
    dir:=t.TempDir()
    if _,e:=Prepare("relative.exe"); e==nil { t.Fatal("relative") }
    if pi,e:=launch(0x12345678,fixture(t),[]string{"worker",dir}); e==nil {
        syscall.TerminateProcess(pi.Process,1)
        syscall.CloseHandle(pi.Thread)
        syscall.CloseHandle(pi.Process)
        t.Fatal("invalid job accepted")
    }
    absent(t,dir,"started")
}

func TestStopBeforeResume(t *testing.T) {
    dir:=t.TempDir()
    w,e:=Prepare(fixture(t),"worker",dir)
    if e!=nil { t.Fatal(e) }
    if e=w.Stop(); e!=nil { t.Fatal(e) }
    if w.Resume()==nil || w.Stop()!=nil { t.Fatal("terminal fence") }
    absent(t,dir,"started")
}

func TestBlockedTree(t *testing.T) {
    dir:=t.TempDir()
    w,e:=Prepare(fixture(t),"worker",dir)
    if e!=nil { t.Fatal(e) }
    defer w.Stop()
    if e=w.Resume(); e!=nil { t.Fatal(e) }
    if w.Resume()==nil { t.Fatal("double resume") }
    leaf:=pin(t,dir,"pid")
    waitFile(t,dir,"armed")
    var member uint32
    ok,_,_:=inJob.Call(uintptr(leaf),uintptr(w.job),uintptr(unsafe.Pointer(&member)))
    if n,e:=w.active(); ok==0 || member==0 || e!=nil || n!=2 { t.Fatal("tree membership",n,e) }
    if e=w.Stop(); e!=nil { t.Fatal(e) }
    if s,e:=syscall.WaitForSingleObject(leaf,0); e!=nil || s!=0 { t.Fatal("leaf survived") }
    time.Sleep(1150*time.Millisecond)
    absent(t,dir,"late")
}

func TestStopRace(t *testing.T) {
    for i:=0;i<12;i++ {
        dir:=t.TempDir()
        w,e:=Prepare(fixture(t),"worker",dir)
        if e!=nil { t.Fatal(e) }
        var group sync.WaitGroup
        start:=make(chan struct{})
        group.Add(5)
        go func(){defer group.Done(); <-start; _=w.Resume()}()
        for k:=0;k<4;k++ {go func(){defer group.Done(); <-start; if e:=w.Stop(); e!=nil {t.Error(e)}}()}
        close(start)
        group.Wait()
        if w.Resume()==nil { t.Fatal("reopened") }
        absent(t,dir,"late")
    }
}

func TestSupervisorExit(t *testing.T) {
    if dir:=os.Getenv("GUARD_CHILD_DIR");dir!="" {
        w,e:=Prepare(fixture(t),"worker",dir)
        if e!=nil { t.Fatal(e) }
        defer w.Stop()
        if e=os.WriteFile(filepath.Join(dir,"root"),[]byte(fmt.Sprint(w.pi.ProcessId)),0600);e!=nil {t.Fatal(e)}
        time.Sleep(12*time.Second)
        return
    }
    dir:=t.TempDir()
    cmd:=exec.Command(os.Args[0],"-test.run=^TestSupervisorExit$")
    cmd.Env=append(os.Environ(),"GUARD_CHILD_DIR="+dir)
    if e:=cmd.Start();e!=nil {t.Fatal(e)}
    defer func(){if cmd.ProcessState==nil {cmd.Process.Kill();cmd.Wait()}}()
    root:=pin(t,dir,"root")
    if e:=cmd.Process.Kill();e!=nil {t.Fatal(e)}
    if cmd.Wait()==nil {t.Fatal("expected abrupt exit")}
    if s,e:=syscall.WaitForSingleObject(root,3000);e!=nil || s!=0 {t.Fatal("orphaned suspended worker")}
    absent(t,dir,"started")
}
