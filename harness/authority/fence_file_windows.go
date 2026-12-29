package nativeissuer

import (
    "os"
    "path/filepath"
    "syscall"
)

// Share mode zero excludes other opens for read, write and deletion for the
// handle lifetime. The parent must still be a trusted, isolated directory.
func openFenceFile(path string, allowCreate bool) (*os.File,error) {
    if !filepath.IsAbs(path) { return nil,ErrDenied }
    ptr,err:=syscall.UTF16PtrFromString(path)
    if err!=nil {return nil,ErrDenied}
    disposition:=uint32(syscall.OPEN_EXISTING)
    if allowCreate {disposition=syscall.OPEN_ALWAYS}
    h,err:=syscall.CreateFile(ptr,syscall.GENERIC_READ|syscall.GENERIC_WRITE,0,nil,
        disposition,syscall.FILE_FLAG_OPEN_REPARSE_POINT|syscall.FILE_ATTRIBUTE_NORMAL,0)
    if err!=nil {return nil,ErrDenied}
    var info syscall.ByHandleFileInformation
    if syscall.GetFileInformationByHandle(h,&info)!=nil ||
        info.FileAttributes&(syscall.FILE_ATTRIBUTE_DIRECTORY|syscall.FILE_ATTRIBUTE_REPARSE_POINT)!=0 ||
        info.NumberOfLinks!=1 {
        syscall.CloseHandle(h)
        return nil,ErrDenied
    }
    return os.NewFile(uintptr(h),path),nil
}
