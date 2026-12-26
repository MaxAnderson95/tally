package store_test

import (
	"testing"

	"github.com/MaxAnderson95/tally/internal/store"
)

func TestLockKeepsASecondServerOut(t *testing.T) {
	dir := t.TempDir()
	first, err := store.Lock(dir)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := store.Lock(dir); err == nil {
		t.Error("a second server got the same directory")
	}
	_ = first.Close()
	again, err := store.Lock(dir)
	if err != nil {
		t.Fatalf("after the first server stopped: %v", err)
	}
	_ = again.Close()
}
