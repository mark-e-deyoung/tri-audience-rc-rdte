package nativeissuer

import (
    "errors"
    "os"
    "path/filepath"
    "testing"
)

func TestWindowsFenceExclusiveLifetime(t *testing.T) {
    path:=filepath.Join(t.TempDir(),"receipt")
    first,e:=openDurableFence(path)
    if e!=nil {t.Fatal(e)}
    defer func(){if first.file!=nil {_=first.close()}}()
    if e=first.reserve("one");e!=nil {t.Fatal(e)}
    if second,err:=openDurableFence(path);second!=nil || !errors.Is(err,ErrDenied) {
        if second!=nil {_=second.close()}
        t.Fatal("second writer admitted")
    }
    if os.Rename(path,path+".changed")==nil {t.Fatal("rename during ownership")}
    if e=first.close();e!=nil {t.Fatal(e)}
    next,e:=openDurableFence(path)
    if e!=nil {t.Fatal(e)}
    defer next.close()
    if !errors.Is(next.reserve("one"),ErrDenied) {t.Fatal("restart replay")}
    if e=next.reserve("two");e!=nil {t.Fatal(e)}
}

func TestWindowsFenceRejectsAliasedFile(t *testing.T) {
    path:=filepath.Join(t.TempDir(),"receipt")
    if e:=os.WriteFile(path,nil,0600);e!=nil {t.Fatal(e)}
    if e:=os.Link(path,path+".alias");e!=nil {t.Fatal(e)}
    if j,e:=openDurableFence(path);j!=nil || !errors.Is(e,ErrDenied) {
        if j!=nil {_=j.close()}
        t.Fatal("multiple links admitted")
    }
}
