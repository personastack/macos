package runtime

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func TestOpenClawWaitDuringDisconnect(t *testing.T) {
	t.Parallel()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		upgrader := websocket.Upgrader{}
		peer, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		// A gateway can restart immediately after accepting the operator.
		_ = peer.Close()
	}))
	defer server.Close()

	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	// Exercise both orderings of the first wait and the reader observing EOF.
	for range 64 {
		checkOpenClawDisconnect(t, ctx, server.URL)
	}
}

func checkOpenClawDisconnect(t *testing.T, ctx context.Context, address string) {
	t.Helper()
	conn, _, err := websocket.DefaultDialer.DialContext(ctx, "ws"+strings.TrimPrefix(address, "http"), nil)
	if err != nil {
		t.Fatal(err)
	}
	session := newOpenClawRPCSessionForRun(conn, nil, "run", "agent")
	defer session.close()
	request := openClawRequest{Type: "req", Method: "agent.wait", ID: "wait-run"}
	_, err = session.call(ctx, request)
	if err == nil || ctx.Err() != nil {
		t.Fatalf("expected prompt disconnect on pending wait, got %v", err)
	}
	<-session.closed
	_, nextErr := session.call(ctx, request)
	if nextErr == nil || nextErr != session.currentError() {
		t.Fatalf("later wait lost original disconnect: %v", nextErr)
	}
}
