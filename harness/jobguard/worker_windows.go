// Package jobguard bounds the lifetime of a trusted local worker.
// It supplies no authentication, consent, sandbox or network interface.
// Callers must select the executable and its arguments under local policy.
package jobguard

import (
    "errors"
    "fmt"
    "path/filepath"
    "runtime"
    "strings"
    "sync"
    "syscall"
    "time"
    "unsafe"
)

var kernel = syscall.NewLazyDLL("kernel32.dll")
var (
    makeJob = kernel.NewProc("CreateJobObjectW")
    setJob = kernel.NewProc("SetInformationJobObject")
    queryJob = kernel.NewProc("QueryInformationJobObject")
    inJob = kernel.NewProc("IsProcessInJob")
    initAttrs = kernel.NewProc("InitializeProcThreadAttributeList")
    setAttr = kernel.NewProc("UpdateProcThreadAttribute")
    freeAttrs = kernel.NewProc("DeleteProcThreadAttributeList")
    create = kernel.NewProc("CreateProcessW")
    resume = kernel.NewProc("ResumeThread")
    terminate = kernel.NewProc("TerminateJobObject")
)

type startupEx struct {
    syscall.StartupInfo
    attrs *byte
}

// Worker is single-use. Do not copy. Stop also releases the kernel handles.
type Worker struct {
    mu sync.Mutex
    job syscall.Handle
    pi syscall.ProcessInformation
    running, closed bool
    outcome error
}

func launch(job syscall.Handle, path string, args []string) (syscall.ProcessInformation, error) {
    var pi syscall.ProcessInformation
    app, err := syscall.UTF16PtrFromString(path)
    if err != nil { return pi, err }
    words := []string{syscall.EscapeArg(path)}
    for _, arg := range args { words = append(words, syscall.EscapeArg(arg)) }
    line, err := syscall.UTF16FromString(strings.Join(words, " "))
    if err != nil { return pi, err }
    var n uintptr
    initAttrs.Call(0,1,0,uintptr(unsafe.Pointer(&n)))
    if n == 0 || n > 1<<20 { return pi, errors.New("invalid attribute size") }
    block := make([]byte,n)
    var pin runtime.Pinner
    pin.Pin(&block[0])
    pin.Pin(&job)
    defer pin.Unpin()
    ok,_,e := initAttrs.Call(uintptr(unsafe.Pointer(&block[0])),1,0,uintptr(unsafe.Pointer(&n)))
    if ok == 0 { return pi,fmt.Errorf("attributes: %w",e) }
    defer freeAttrs.Call(uintptr(unsafe.Pointer(&block[0])))
    ok,_,e = setAttr.Call(uintptr(unsafe.Pointer(&block[0])),0,0x2000d,uintptr(unsafe.Pointer(&job)),unsafe.Sizeof(job),0,0)
    if ok == 0 { return pi,fmt.Errorf("job list: %w",e) }
    si := startupEx{attrs:&block[0]}
    si.Cb = uint32(unsafe.Sizeof(si))
    // EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED | CREATE_NO_WINDOW.
    ok,_,e = create.Call(uintptr(unsafe.Pointer(app)),uintptr(unsafe.Pointer(&line[0])),0,0,0,0x08080004,0,0,uintptr(unsafe.Pointer(&si)),uintptr(unsafe.Pointer(&pi)))
    if ok == 0 { return pi,fmt.Errorf("create suspended: %w",e) }
    return pi,nil
}

// Prepare creates a suspended worker already in a kill-on-close job.
// The caller owns Stop on every successful return, even without Resume.
func Prepare(path string, args ...string) (*Worker,error) {
    if unsafe.Sizeof(uintptr(0)) != 8 || !filepath.IsAbs(path) { return nil,errors.New("absolute path and 64-bit Windows required") }
    h,_,e := makeJob.Call(0,0)
    if h == 0 { return nil,fmt.Errorf("create job: %w",e) }
    w := &Worker{job:syscall.Handle(h)}
    // JOBOBJECT_EXTENDED_LIMIT_INFORMATION, Windows x64/arm64 ABI.
    var limits [18]uint64
    limits[2] = 0x2000
    ok,_,e := setJob.Call(h,9,uintptr(unsafe.Pointer(&limits)),unsafe.Sizeof(limits))
    if ok == 0 { syscall.CloseHandle(w.job); return nil,fmt.Errorf("limits: %w",e) }
    var err error
    w.pi,err = launch(w.job,path,args)
    if err != nil { syscall.CloseHandle(w.job); return nil,err }
    var yes uint32
    ok,_,_ = inJob.Call(uintptr(w.pi.Process),h,uintptr(unsafe.Pointer(&yes)))
    n,err := w.active()
    if ok == 0 || yes == 0 || err != nil || n != 1 {
        return nil,errors.Join(errors.New("initial membership unverified"),w.Stop())
    }
    return w,nil
}

func (w *Worker) active() (uint32,error) {
    var data [6]uint64
    ok,_,e := queryJob.Call(uintptr(w.job),1,uintptr(unsafe.Pointer(&data)),unsafe.Sizeof(data),0)
    if ok == 0 { return 0,fmt.Errorf("accounting: %w",e) }
    return uint32(data[5]),nil
}

func (w *Worker) Resume() error {
    w.mu.Lock()
    defer w.mu.Unlock()
    if w.closed || w.running || w.job == 0 { return errors.New("resume denied") }
    prev,_,_ := resume.Call(uintptr(w.pi.Thread))
    if prev != 1 { return errors.Join(errors.New("unexpected suspend count"),w.stopLocked()) }
    w.running = true
    return nil
}

// Stop and Resume serialize only short lifecycle operations, never worker
// callbacks. A nil result requires zero active processes and a signaled root.
func (w *Worker) Stop() error {
    w.mu.Lock()
    defer w.mu.Unlock()
    return w.stopLocked()
}

// Kernel job accounting can reach zero before a descendant handle signals.
// Hold independent process handles across termination. Unknown ownership or
// an oversized tree prevents a positive drain receipt but never skips STOP.
func (w *Worker) pinMembers() ([]syscall.Handle,error) {
    var ids [129]uint64
    ok,_,e := queryJob.Call(uintptr(w.job),3,uintptr(unsafe.Pointer(&ids)),unsafe.Sizeof(ids),0)
    if ok==0 { return nil,fmt.Errorf("job members: %w",e) }
    count:=int(ids[0]>>32)
    if count>128 || count!=int(uint32(ids[0])) { return nil,errors.New("incomplete job members") }
    var handles []syscall.Handle
    for _,pid:=range ids[1:count+1] {
        if pid==0 || pid>0xffffffff {return handles,errors.New("invalid job member")}
        if uint32(pid)==w.pi.ProcessId { continue }
        h,err:=syscall.OpenProcess(0x101000,false,uint32(pid))
        if err!=nil { return handles,fmt.Errorf("pin member: %w",err) }
        handles=append(handles,h)
        var member uint32
        ok,_,_:=inJob.Call(uintptr(h),uintptr(w.job),uintptr(unsafe.Pointer(&member)))
        if ok==0 || member!=1 { return handles,errors.New("member identity changed") }
    }
    return handles,nil
}

func (w *Worker) stopLocked() error {
    if w.closed { return w.outcome }
    w.closed = true
    if w.job == 0 { w.outcome = errors.New("uninitialized worker"); return w.outcome }
    end := time.Now().Add(3*time.Second)
    handles,pinErr:=w.pinMembers()
    ok,_,e := terminate.Call(uintptr(w.job),1)
    if ok == 0 { w.outcome = fmt.Errorf("terminate: %w",e) }
    for w.outcome == nil {
        n,err := w.active()
        state,waitErr := syscall.WaitForSingleObject(w.pi.Process,0)
        if err != nil || waitErr != nil { w.outcome = errors.Join(err,waitErr); break }
        if !time.Now().Before(end) { w.outcome = errors.New("drain unknown"); break }
        if n == 0 && state == syscall.WAIT_OBJECT_0 {
            drained:=true
            for _,h:=range handles {
                signal,err:=syscall.WaitForSingleObject(h,0)
                if err!=nil { w.outcome=err; break }
                if signal!=syscall.WAIT_OBJECT_0 {drained=false}
            }
            if drained {break}
        }
        time.Sleep(5*time.Millisecond)
    }
    for _,h:=range handles {w.outcome=errors.Join(w.outcome,syscall.CloseHandle(h))}
    w.outcome = errors.Join(w.outcome,pinErr,syscall.CloseHandle(w.job),syscall.CloseHandle(w.pi.Thread),syscall.CloseHandle(w.pi.Process))
    return w.outcome
}
