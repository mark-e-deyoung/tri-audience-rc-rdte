package nativeissuer

import (
    "context"
    "crypto/sha256"
    "encoding/hex"
    "errors"

    "winbot/nativeissuer/internal/jobguard"
)

// One locally enrolled operation. Neither the operation ID nor the measured
// workload may be chosen by the transport. Reuse the same ID across restarts.
// A durable reservation means the outcome is unresolved until witnessed.
type reservedController struct {
    controller *LocalController
    journal *durableFence
}

func reservationDigest(operation,workload [32]byte) [32]byte {
    data:=append([]byte("reserved-workload/1\x00"),operation[:]...)
    return sha256.Sum256(append(data,workload[:]...))
}

func openReservedController(ctx context.Context, path string, owner,operation,workload [32]byte,
    prepare func()(*jobguard.Worker,[32]byte,error)) (*reservedController,error) {
    if ctx==nil || ctx.Err()!=nil || owner==[32]byte{} || operation==[32]byte{} ||
        workload==[32]byte{} || prepare==nil {return nil,ErrDenied}
    journal,err:=loadFence(path,false)
    if err!=nil {return nil,ErrDenied}
    controller,err:=NewLocalController(ctx,owner,reservationDigest(operation,workload),
        func()(*jobguard.Worker,[32]byte,error){
            // Called only after both signatures pass. A stop during sync or
            // preparation invalidates admission even if the record was written.
            if journal.reserve("operation/1:"+hex.EncodeToString(operation[:]))!=nil {
                return nil,[32]byte{},ErrDenied
            }
            if ctx.Err()!=nil {return nil,[32]byte{},ErrDenied}
            worker,actual,e:=prepare()
            return worker,reservationDigest(operation,actual),e
        })
    if err!=nil {return nil,errors.Join(err,journal.close())}
    return &reservedController{controller:controller,journal:journal},nil
}

// Keep exclusive ownership while a preparation or drain is unresolved.
func (r *reservedController) close() error {
    if err:=r.controller.Close();err!=nil {return err}
    return r.journal.close()
}
