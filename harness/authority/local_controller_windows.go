package nativeissuer

import (
    "context"
    "fmt"
    "os"
    "strings"
    "syscall"
    "unsafe"
    "sync"
    "time"

    "winbot/nativeissuer/internal/jobguard"
)

// LocalController is for the protected Windows host. It cannot register a
// workload over transport. Each instance has one immutable enrolled task.
// Only trusted startup code may supply the owner key and preparation routine.
// The routine must hold custody of the executable and all inputs from
// measurement through execution and return an already suspended worker.
type LocalController struct {
    gate *Gate
    done chan struct{}
    stopped chan struct{}
    once sync.Once
}

// NewLocalController must run inside the interactive user process. No remote
// identity, API key, mode or desktop selection is accepted here.
func NewLocalController(ctx context.Context, owner, workload [32]byte,
    prepare func() (*jobguard.Worker,[32]byte,error)) (*LocalController,error) {
    if ctx==nil || ctx.Err()!=nil || prepare==nil {return nil,ErrDenied}
    c:=&LocalController{done:make(chan struct{}),stopped:make(chan struct{})}
    observe:=func()(desktop,error){
        select {
        case <-ctx.Done():return desktop{},ErrDenied
        case <-c.done:return desktop{},ErrDenied
        default:return controllerDesktop()
        }
    }
    g,err:=newGate(workloadPolicy{owner:owner,workload:workload},observe,
        func()(controlledWorker,[32]byte,error){
            w,digest,e:=prepare()
            if w==nil {return nil,digest,ErrDenied}
            return w,digest,e
        })
    if err!=nil || g.refresh()!=nil {return nil,ErrDenied}
    c.gate=g
    go func(){
        defer close(c.stopped)
        defer c.once.Do(func(){close(c.done)})
        _=g.Watch(c.done)
    }()
    return c,nil
}

// Request is a local challenge. Retain the opaque value in the host and
// send only the separate signing messages through authenticated channels.
func (c *LocalController) Request(caller [32]byte,kind PrincipalKind,ttl time.Duration)(GrantRequest,error){
    return c.gate.Request(caller,kind,ttl)
}

func (c *LocalController) Admit(r GrantRequest, ownerProof, callerProof []byte) error {
    return c.gate.Admit(r,ownerProof,callerProof)
}

func (c *LocalController) StopNow(){c.gate.StopNow()}
func (c *LocalController) HumanActivity(){c.gate.HumanActivity()}
func (c *LocalController) Snapshot() Snapshot {return c.gate.Snapshot()}

// Close revokes the grant and waits for the witness loop, not an arbitrary
// preparation callback. A pending preparation cannot resume after revocation.
func (c *LocalController) Close() error {
    c.once.Do(func(){close(c.done)})
    c.gate.StopNow()
    <-c.stopped
    a:=c.gate.issuer
    a.mu.Lock()
    defer a.mu.Unlock()
    if a.preparing || a.drainUnknown {return ErrOutcomeUnknown}
    return nil
}

// This controller is limited to the active local console. No content,
// key codes, coordinates or user identity leave the process. A change
// in the session input tick is a veto, never evidence of user consent.
// Programmatic activity can also trigger it. Equal ticks can coalesce.
func controllerDesktop() (desktop,error) {
 var session uint32
 kernel32:=syscall.NewLazyDLL("kernel32.dll")
 found,_,_:=kernel32.NewProc("ProcessIdToSessionId").Call(uintptr(os.Getpid()),uintptr(unsafe.Pointer(&session)))
 if found==0 || session==0 || session==0xffffffff {return desktop{},ErrDenied}
 wts:=syscall.NewLazyDLL("wtsapi32.dll")
 var state *uint32
 var length uint32
 ok,_,_:=wts.NewProc("WTSQuerySessionInformationW").Call(0,uintptr(session),8,uintptr(unsafe.Pointer(&state)),uintptr(unsafe.Pointer(&length)))
 if ok==0 || state==nil {return desktop{},ErrDenied}
 defer wts.NewProc("WTSFreeMemory").Call(uintptr(unsafe.Pointer(state)))
 if length!=4 || *state!=0 {return desktop{},ErrDenied}
 var tok syscall.Token
 current,e:=syscall.GetCurrentProcess()
 if e!=nil {return desktop{},ErrDenied}
 if e=syscall.OpenProcessToken(current,syscall.TOKEN_QUERY,&tok); e!=nil {return desktop{},ErrDenied}
 defer tok.Close()
 var stats [16]uint64
 var size uint32
 if e=syscall.GetTokenInformation(tok,syscall.TokenStatistics,(*byte)(unsafe.Pointer(&stats)),uint32(unsafe.Sizeof(stats)),&size);e!=nil || size<16 {return desktop{},ErrDenied}
 auth:=stats[1]
 if auth==0 {return desktop{},ErrDenied}
 ui:=syscall.NewLazyDLL("user32.dll")
 handle,_,_:=ui.NewProc("OpenInputDesktop").Call(0,0,1)
 if handle==0 {return desktop{},ErrDenied}
 defer ui.NewProc("CloseDesktop").Call(handle)
 var name [128]uint16
 ok,_,_=ui.NewProc("GetUserObjectInformationW").Call(handle,2,uintptr(unsafe.Pointer(&name)),unsafe.Sizeof(name),uintptr(unsafe.Pointer(&size)))
 if ok==0 || !strings.EqualFold(syscall.UTF16ToString(name[:]),"default") {return desktop{},ErrDenied}
 active,_,_:=syscall.NewLazyDLL("kernel32.dll").NewProc("WTSGetActiveConsoleSessionId").Call()
 if uint32(active)!=session || session==0xffffffff {return desktop{},ErrDenied}
 var sample struct{ Size,Tick uint32 }
 sample.Size=uint32(unsafe.Sizeof(sample))
 ok,_,_=ui.NewProc("GetLastInputInfo").Call(uintptr(unsafe.Pointer(&sample)))
 if ok==0 {return desktop{},ErrDenied}
 return desktop{session:session,logon:fmt.Sprintf("%016x",auth),active:true,inputDefault:true,inputTick:sample.Tick},nil
}
