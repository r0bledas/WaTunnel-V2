package transport

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	_ "modernc.org/sqlite"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	"google.golang.org/protobuf/proto"

	"github.com/r0bledas/WaTunnel-V2/go/pkg/wah2"
)

// PairingStatus describes the live WhatsApp Multi-Device link state.
type PairingStatus struct {
	Connected bool   `json:"connected"`
	LoggedIn  bool   `json:"loggedIn"`
	JID       string `json:"jid"`
	PairCode  string `json:"pairCode"`
	LastError string `json:"lastError"`
}

// WhatsmeowTransport implements proxy.Transport using pure-Go tulir/whatsmeow + modernc.org/sqlite.
// Zero CGO required; compiles natively for Windows, macOS, Linux, Android, and iOS (gomobile).
type WhatsmeowTransport struct {
	client    *whatsmeow.Client
	targetJID types.JID
	rawTarget string

	mu         sync.Mutex
	recvFn     func(kind, text string, doc []byte)
	pairCode   string
	lastErr    string
	seenIDs    map[string]struct{}
	seenList   []string
	sentHashes map[string]time.Time
}

// NewWhatsmeowTransport initializes the SQLite session store and WhatsApp client under dbDir.
func NewWhatsmeowTransport(ctx context.Context, dbDir, targetJIDStr string) (*WhatsmeowTransport, error) {
	if err := os.MkdirAll(dbDir, 0o755); err != nil {
		return nil, err
	}
	dbPath := filepath.Join(dbDir, "whatsmeow.db")
	dsn := fmt.Sprintf("file:%s?_pragma=foreign_keys(1)&_pragma=busy_timeout(5000)", filepath.ToSlash(dbPath))
	container, err := sqlstore.New(ctx, "sqlite", dsn, waLog.Noop)
	if err != nil {
		return nil, fmt.Errorf("whatsmeow sqlstore: %w", err)
	}
	deviceStore, err := container.GetFirstDevice(ctx)
	if err != nil {
		return nil, fmt.Errorf("whatsmeow get device: %w", err)
	}
	cli := whatsmeow.NewClient(deviceStore, waLog.Noop)

	t := &WhatsmeowTransport{
		client:     cli,
		rawTarget:  strings.TrimSpace(targetJIDStr),
		seenIDs:    make(map[string]struct{}),
		sentHashes: make(map[string]time.Time),
	}
	if t.rawTarget != "" {
		if jid, err := types.ParseJID(t.rawTarget); err == nil {
			t.targetJID = jid
		}
	}
	cli.AddEventHandler(t.handleEvent)
	return t, nil
}

// SetReceiver registers the callback invoked for inbound WAH2 text/doc messages.
func (t *WhatsmeowTransport) SetReceiver(fn func(kind, text string, doc []byte)) {
	t.mu.Lock()
	t.recvFn = fn
	t.mu.Unlock()
}

// Connect opens the WhatsApp WebSocket connection.
func (t *WhatsmeowTransport) Connect() error {
	if err := t.client.Connect(); err != nil {
		t.mu.Lock()
		t.lastErr = err.Error()
		t.mu.Unlock()
		return err
	}
	return nil
}

// Disconnect closes the WhatsApp WebSocket cleanly.
func (t *WhatsmeowTransport) Disconnect() {
	t.client.Disconnect()
}

// GetQRChannel returns the QR login event channel when not yet paired.
func (t *WhatsmeowTransport) GetQRChannel(ctx context.Context) (<-chan whatsmeow.QRChannelItem, error) {
	return t.client.GetQRChannel(ctx)
}

// RequestPairCode pairs this device using a phone number link code (ideal on iPhone without a 2nd camera).
func (t *WhatsmeowTransport) RequestPairCode(ctx context.Context, phone string) (string, error) {
	if !t.client.IsConnected() {
		if err := t.client.Connect(); err != nil {
			t.mu.Lock()
			t.lastErr = err.Error()
			t.mu.Unlock()
			return "", err
		}
	}
	clean := strings.TrimSpace(strings.TrimPrefix(phone, "+"))
	// WhatsApp strictly validates clientDisplayName as "Browser (OS)" or returns 400 bad-request.
	code, err := t.client.PairPhone(ctx, clean, true, whatsmeow.PairClientChrome, "Chrome (Mac OS)")
	t.mu.Lock()
	if err != nil {
		t.lastErr = err.Error()
	} else {
		t.pairCode = code
		t.lastErr = ""
	}
	t.mu.Unlock()
	return code, err
}

// Status returns the current connection and pairing status.
func (t *WhatsmeowTransport) Status() PairingStatus {
	t.mu.Lock()
	pc := t.pairCode
	le := t.lastErr
	t.mu.Unlock()
	jidStr := ""
	if t.client.Store.ID != nil {
		jidStr = t.client.Store.ID.String()
	}
	return PairingStatus{
		Connected: t.client.IsConnected(),
		LoggedIn:  t.client.IsLoggedIn(),
		JID:       jidStr,
		PairCode:  pc,
		LastError: le,
	}
}

func (t *WhatsmeowTransport) resolvedTarget() (types.JID, error) {
	t.mu.Lock()
	tj := t.targetJID
	t.mu.Unlock()
	if !tj.IsEmpty() {
		return tj, nil
	}
	if t.client.Store.ID != nil {
		return t.client.Store.ID.ToNonAD(), nil
	}
	return types.EmptyJID, fmt.Errorf("no target JID configured and client not logged in")
}

func (t *WhatsmeowTransport) recordSentHash(data []byte) {
	sum := sha256.Sum256(data)
	key := hex.EncodeToString(sum[:])
	now := time.Now()
	t.mu.Lock()
	defer t.mu.Unlock()
	t.sentHashes[key] = now
	if len(t.sentHashes) > 512 {
		cutoff := now.Add(-120 * time.Second)
		for k, ts := range t.sentHashes {
			if ts.Before(cutoff) {
				delete(t.sentHashes, k)
			}
		}
	}
}

func (t *WhatsmeowTransport) isSentEcho(data []byte) bool {
	sum := sha256.Sum256(data)
	key := hex.EncodeToString(sum[:])
	t.mu.Lock()
	defer t.mu.Unlock()
	ts, ok := t.sentHashes[key]
	if !ok {
		return false
	}
	if time.Since(ts) > 120*time.Second {
		delete(t.sentHashes, key)
		return false
	}
	return true
}

// SendText sends an inline WAH2 text frame ("W2:<b64url>").
func (t *WhatsmeowTransport) SendText(text string) error {
	dest, err := t.resolvedTarget()
	if err != nil {
		return err
	}
	clean := strings.TrimSpace(text)
	t.recordSentHash([]byte(clean))
	msg := &waE2E.Message{Conversation: proto.String(clean)}
	resp, err := t.client.SendMessage(context.Background(), dest, msg)
	if err == nil && resp.ID != "" {
		t.markSeen(resp.ID)
	}
	return err
}

// SendDoc uploads raw binary WAH2 bytes via Media CDN as a DocumentMessage (caption "W2D").
func (t *WhatsmeowTransport) SendDoc(data []byte, filename string) error {
	dest, err := t.resolvedTarget()
	if err != nil {
		return err
	}
	t.recordSentHash(data)
	up, err := t.client.Upload(context.Background(), data, whatsmeow.MediaDocument)
	if err != nil {
		return fmt.Errorf("media upload: %w", err)
	}
	msg := &waE2E.Message{
		DocumentMessage: &waE2E.DocumentMessage{
			URL:           proto.String(up.URL),
			DirectPath:    proto.String(up.DirectPath),
			MediaKey:      up.MediaKey,
			Mimetype:      proto.String("application/octet-stream"),
			Title:         proto.String(filename),
			FileName:      proto.String(filename),
			FileEncSHA256: up.FileEncSHA256,
			FileSHA256:    up.FileSHA256,
			FileLength:    proto.Uint64(uint64(len(data))),
			Caption:       proto.String(wah2.DocCaption),
		},
	}
	resp, err := t.client.SendMessage(context.Background(), dest, msg)
	if err == nil && resp.ID != "" {
		t.markSeen(resp.ID)
	}
	return err
}

func (t *WhatsmeowTransport) markSeen(id string) bool {
	if id == "" {
		return true
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if _, exists := t.seenIDs[id]; exists {
		return false
	}
	t.seenIDs[id] = struct{}{}
	t.seenList = append(t.seenList, id)
	if len(t.seenList) > 512 {
		old := t.seenList[0]
		t.seenList = t.seenList[1:]
		delete(t.seenIDs, old)
	}
	return true
}

func (t *WhatsmeowTransport) handleEvent(evt any) {
	msgEvt, ok := evt.(*events.Message)
	if !ok || msgEvt == nil || msgEvt.Message == nil {
		return
	}
	if !t.markSeen(msgEvt.Info.ID) {
		return
	}
	// Restrict inbound packets to the configured target group JID or own self-chat (PN or LID).
	if dest, err := t.resolvedTarget(); err == nil {
		chat := msgEvt.Info.Chat.ToNonAD()
		if t.rawTarget != "" {
			if chat != dest.ToNonAD() {
				return
			}
		} else {
			if msgEvt.Info.IsGroup {
				return
			}
			ownLID := t.client.Store.LID.ToNonAD()
			samePN := chat == dest.ToNonAD()
			sameLID := !ownLID.IsEmpty() && chat == ownLID
			selfHidden := msgEvt.Info.IsFromMe && chat.Server == types.HiddenUserServer
			if !samePN && !sameLID && !selfHidden {
				return
			}
		}
	}

	m := msgEvt.Message
	if doc := m.GetDocumentMessage(); doc != nil && strings.TrimSpace(doc.GetCaption()) == wah2.DocCaption {
		blob, err := t.client.Download(context.Background(), doc)
		if err != nil {
			t.mu.Lock()
			t.lastErr = "download: " + err.Error()
			t.mu.Unlock()
			return
		}
		if t.isSentEcho(blob) {
			return
		}
		t.mu.Lock()
		fn := t.recvFn
		t.mu.Unlock()
		if fn != nil {
			go fn("doc", "", blob)
		}
		return
	}

	text := strings.TrimSpace(m.GetConversation())
	if text == "" && m.GetExtendedTextMessage() != nil {
		text = strings.TrimSpace(m.GetExtendedTextMessage().GetText())
	}
	if strings.HasPrefix(text, wah2.InlinePrefix) {
		if t.isSentEcho([]byte(text)) {
			return
		}
		t.mu.Lock()
		fn := t.recvFn
		t.mu.Unlock()
		if fn != nil {
			go fn("text", text, nil)
		}
	}
}
