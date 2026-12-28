# mautrix-imessage has no tagged releases and no official Homebrew formula.
# This formula pins a known-good commit of master and builds from source
# (the upstream CI artifacts live on mau.dev with unstable URLs, so they
# cannot be pinned by sha256).
#
# To bump: update PINNED_COMMIT + version (commit date) + sha256 of
# https://github.com/mautrix/imessage/archive/<commit>.tar.gz.
class MautrixImessage < Formula
  PINNED_COMMIT = "300ba6d0e5566d1f841d42ee1555779a9b6fa4be".freeze

  desc "Matrix <-> iMessage puppeting bridge (standard Mac connector)"
  homepage "https://github.com/mautrix/imessage"
  url "https://github.com/mautrix/imessage/archive/#{PINNED_COMMIT}.tar.gz"
  # Date of the pinned commit — keeps versions monotonic across bumps.
  version "2026.05.14"
  sha256 "7286820d1ef9642f7459581e823777f8bcf6888929666a8ab7d759c4ce5cf140"
  license "AGPL-3.0-or-later"
  revision 6

  depends_on "cmake" => :build
  depends_on "go" => :build
  depends_on "pkgconf" => :build
  # Runtime, for media conversion: macOS ships sips (HEIC->JPEG) and
  # afconvert (CAF->M4A), but nothing that converts MOV/3GP video to MP4.
  # Without ffmpeg the history importer leaves videos in a format no browser
  # plays, and does so SILENTLY — it falls back to the system tools and
  # reports no error. The bridge itself execs `ffmpeg` from PATH for voice
  # messages (CAF -> ogg/opus): see the service's PATH below. Declared here
  # so the connector never installs half a converter.
  depends_on "ffmpeg"
  # HEIC/HEIF photos from the iPhone -> JPEG for Matrix clients (built with
  # the `libheif` tag, see install). Linked dynamically.
  depends_on "libheif"
  depends_on :macos

  # mautrix-imessage pins a legacy mautrix-go (v0.16.x line) whose crypto
  # links libolm through cgo — no goolm build tag on that line. Homebrew-core
  # dropped the libolm formula (upstream olm is unmaintained), so olm is
  # vendored here and linked STATICALLY: the installed binary has no
  # runtime dependency on it.
  # Resend a failed message as SMS from Matrix: react with 📱 on it, or
  # `!im sms` (in reply to it, else the chat's latest failed message).
  # Messages.app has no scriptable "Send as Text Message": the text and each
  # attachment are sent again on the SMS account (Text Message Forwarding
  # through the iPhone). The SMS echo takes over the failed message's Matrix
  # event (dedup entry pointing at it, old bridge row dropped since
  # message.mxid is UNIQUE): no second message in the room. DMs with a phone
  # number only. NOT verified end to end yet: if Messages files the SMS in a
  # separate "SMS;-;+33…" chat instead of the merged "any;-;+33…", it lands
  # in a new room and the failed message is not replaced.
  #
  # Read on Matrix, read on the iPhone: the Mac connector's SendReadReceipt
  # does nothing (AppleScript cannot mark read, writing chat.db does not
  # sync). What syncs is a conversation shown in Messages.app: Messages marks
  # it read and iCloud clears it on the other Apple devices. So a read
  # receipt of the owner (m.read or m.read.private) opens the conversation in
  # Messages (`open -g imessage:<handle>`, then for a moment in front if the
  # background open did not mark it, front app given back), only if chat.db
  # (read-only) still shows it unread; receipts are coalesced per handle and
  # handled one at a time (imessage/mac/markread, tested with a fake
  # Messages). One-to-one conversations only: no URL shows a group. Config:
  # `imessage.mark_read_in_messages` (default true; the config upgrade adds
  # it to existing configs). Needs no new macOS grant: open(1), lsappinfo(1)
  # and the Full Disk Access the bridge already has. Logs counts only.
  patch :DATA

  resource "libolm" do
    url "https://gitlab.matrix.org/matrix-org/olm/-/archive/3.2.16/olm-3.2.16.tar.gz"
    sha256 "1e90f9891009965fd064be747616da46b232086fe270b77605ec9bda34272a68"
  end

  def install
    olm_prefix = buildpath/"olm-prefix"
    resource("libolm").stage do
      # olm 3.2.16 increments a `T * const` iterator in its list template —
      # ill-formed C++ that recent clang rejects (one of the reasons
      # homebrew-core dropped the formula). One-line fix.
      inreplace "include/olm/list.hh",
                "T * const other_pos = other._data;",
                "T * other_pos = other._data;"
      args = %W[
        -DBUILD_SHARED_LIBS=OFF
        -DCMAKE_BUILD_TYPE=Release
        -DCMAKE_INSTALL_PREFIX=#{olm_prefix}
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5
      ]
      system "cmake", "-S", ".", "-B", "build", *args
      system "cmake", "--build", "build"
      system "cmake", "--install", "build"
    end

    # Recent macOS (27) merges iMessage and SMS chats under the "any" service
    # (chat GUIDs "any;-;+33…"). When Messages.app has no such chat loaded,
    # `send … to chat id` fails with -1728 and the bridge falls back to
    # scripts doing `1st service whose service type = <service>` — with
    # "any", which is no AppleScript constant (-1700), so the send is lost.
    # Map "any" to iMessage for those fallbacks: the buddy lookup then works.
    inreplace "imessage/mac/send.go" do |s|
      s.gsub! "fmt.Sprintf(fallbackScript1, identifier.Service)",
              "fmt.Sprintf(fallbackScript1, scriptService(identifier.Service))"
      s.gsub! "fmt.Sprintf(fallbackScript2, identifier.Service)",
              "fmt.Sprintf(fallbackScript2, scriptService(identifier.Service))"
    end
    (buildpath/"imessage/mac/service_any.go").write <<~GO
      package mac

      // scriptService maps a chat GUID service to an AppleScript service
      // type constant: "any" (merged iMessage/SMS chats) is not one.
      func scriptService(service string) string {
      	if service == "any" {
      		return "iMessage"
      	}
      	return service
      }
    GO

    # Double puppeting through the appservice token, so the owner's own
    # messages keep their real date. Synapse honours `?ts=` only when the
    # requester IS an appservice (rest/client/room.py). Upstream, the literal
    # `login_shared_secret: appservice` does an m.login.application_service
    # login and then sends with the resulting USER token: `ts` is dropped and
    # every message caught up after an outage is dated at catch-up time
    # (contacts' messages, sent by ghosts with the AS token, keep theirs).
    # This legacy mautrix-go (v0.16) predates the `as_token:` double-puppet
    # mode of newer bridges, so add it here: with `appservice` (registration
    # token) or `as_token:<token>`, the double puppet client uses the AS token
    # + `?user_id=` and never logs in. Requires the owner to be in the
    # registration's users namespace (exclusive: false) — exactly what the
    # appservice login already required. The echo marker
    # (fi.mau.double_puppet_source, IsCustomPuppet) is untouched.
    inreplace "custompuppet.go" do |s|
      s.sub! "\tloginSecret := user.bridge.Config.Bridge.LoginSharedSecret\n",
             "\tloginSecret := user.bridge.Config.Bridge.LoginSharedSecret\n" \
             "\tif _, ok := user.masqueradeToken(); ok {\n" \
             "\t\treturn user.useMasquerade()\n" \
             "\t}\n"
      s.sub! "\tclient, err := user.bridge.AS.NewExternalMautrixClient(user.MXID, user.AccessToken, " \
             "user.bridge.Config.Bridge.DoublePuppetServerURL)\n",
             "\tclient, err := user.newDoublePuppetClient()\n"
    end
    (buildpath/"custompuppet_masquerade.go").write <<~GO
      package main

      import (
      	"strings"

      	"maunium.net/go/mautrix"
      )

      // masqueradeSentinel is stored as the user's access token in
      // masquerade mode: never a credential, only "double puppeting is
      // configured" for whoever reads the database (the history importer).
      const masqueradeSentinel = "appservice"

      // masqueradeToken returns the appservice token the double puppet acts
      // with, if login_shared_secret selects masquerade mode.
      func (user *User) masqueradeToken() (string, bool) {
      	secret := user.bridge.Config.Bridge.LoginSharedSecret
      	if secret == "appservice" {
      		return user.bridge.AS.Registration.AppToken, true
      	}
      	if token, ok := strings.CutPrefix(secret, "as_token:"); ok && token != "" {
      		return token, true
      	}
      	return "", false
      }

      // useMasquerade replaces the shared-secret login: nothing to log in to.
      func (user *User) useMasquerade() error {
      	user.log.Debugln("Double puppeting with the appservice token (masquerade, ?user_id=)")
      	if user.AccessToken != masqueradeSentinel {
      		user.AccessToken = masqueradeSentinel
      		user.Update()
      	}
      	return nil
      }

      // newDoublePuppetClient is the double puppet's Matrix client: the
      // stored user token, or in masquerade mode the appservice token with
      // ?user_id= so that Synapse honours ?ts= on caught-up messages.
      func (user *User) newDoublePuppetClient() (*mautrix.Client, error) {
      	client, err := user.bridge.AS.NewExternalMautrixClient(user.MXID, user.AccessToken, user.bridge.Config.Bridge.DoublePuppetServerURL)
      	if err != nil {
      		return nil, err
      	}
      	if token, ok := user.masqueradeToken(); ok {
      		client.AccessToken = token
      		client.SetAppServiceUserID = true
      	}
      	return client, nil
      }
    GO

    # Report failed sends. The Mac connector treats a message as sent as soon
    # as Messages.app writes its row (the "echo"); when iMessage later refuses
    # it (red "!" in Messages, `message.error` set), nothing reaches Matrix:
    # the client keeps showing it as sent and the message silently never
    # leaves the Mac. Upstream already turns a "failed" SendMessageStatus into
    # an error notice + a permanent-failure send status, but the Mac
    # connector's MessageStatusChan() returns nil. Watch chat.db on each
    # fsevent for our own messages whose `error` became non-zero and emit it.
    inreplace "imessage/mac/database.go",
              "\tReadReceipts                 chan *imessage.ReadReceipt\n",
              "\tReadReceipts                 chan *imessage.ReadReceipt\n" \
              "\tsendFailures                 *sendFailureWatcher\n"
    inreplace "imessage/mac/messages.go" do |s|
      s.sub! "\tmac.ReadReceipts = make(chan *imessage.ReadReceipt)\n",
             "\tmac.ReadReceipts = make(chan *imessage.ReadReceipt)\n" \
             "\tmac.sendFailures = newSendFailureWatcher(mac.chatDB, mac.log)\n"
      s.sub! "func (mac *macOSDatabase) MessageStatusChan() <-chan *imessage.SendMessageStatus {\n\treturn nil\n}",
             "func (mac *macOSDatabase) MessageStatusChan() <-chan *imessage.SendMessageStatus {\n" \
             "\treturn mac.sendFailures.channel()\n}"
      s.sub! "\t\t\t\tfor _, receipt := range newReceipts {\n\t\t\t\t\tmac.ReadReceipts <- receipt\n\t\t\t\t}\n",
             "\t\t\t\tfor _, receipt := range newReceipts {\n\t\t\t\t\tmac.ReadReceipts <- receipt\n\t\t\t\t}\n" \
             "\t\t\t\tmac.sendFailures.check()\n"
    end
    (buildpath/"imessage/mac/send_failures.go").write <<~GO
      package mac

      import (
      	"database/sql"
      	"fmt"
      	"time"

      	log "maunium.net/go/maulogger/v2"

      	"go.mau.fi/mautrix-imessage/imessage"
      )

      // Own messages whose send failed (red "!" in Messages.app). Bounded by
      // ROWID (cheap range scan on the primary key) to rows written since the
      // bridge started, and by date to the last day: older failures are not
      // news, and a restart does not re-report them.
      const failedSendsQuery = `
      SELECT message.guid, chat.guid, message.error
      FROM message
      JOIN chat_message_join ON chat_message_join.message_id = message.ROWID
      JOIN chat              ON chat_message_join.chat_id = chat.ROWID
      WHERE message.ROWID > $1 AND message.is_from_me = 1 AND message.error <> 0 AND message.date > $2
      `

      const sendFailureWindow = 24 * time.Hour

      // sendFailureWatcher turns failed sends in chat.db into "failed"
      // SendMessageStatus events. A nil watcher (query could not be
      // prepared) is valid and does nothing.
      type sendFailureWatcher struct {
      	log      log.Logger
      	query    *sql.Stmt
      	minRowID int64
      	reported map[string]int64 // message GUID -> error code already reported
      	statuses chan *imessage.SendMessageStatus
      }

      func newSendFailureWatcher(db *sql.DB, logger log.Logger) *sendFailureWatcher {
      	query, err := db.Prepare(failedSendsQuery)
      	if err != nil {
      		logger.Warnln("Failed to prepare failed sends query, send failures won't be reported:", err)
      		return nil
      	}
      	var minRowID sql.NullInt64
      	if err = db.QueryRow("SELECT MAX(ROWID) FROM message").Scan(&minRowID); err != nil {
      		logger.Warnln("Failed to read last message row ID, send failures won't be reported:", err)
      		return nil
      	}
      	return &sendFailureWatcher{
      		log:      logger,
      		query:    query,
      		minRowID: minRowID.Int64,
      		reported: make(map[string]int64),
      		statuses: make(chan *imessage.SendMessageStatus, 32),
      	}
      }

      func (w *sendFailureWatcher) channel() <-chan *imessage.SendMessageStatus {
      	if w == nil {
      		return nil
      	}
      	return w.statuses
      }

      // check is called from the fsevent handler, under its lock.
      func (w *sendFailureWatcher) check() {
      	if w == nil {
      		return
      	}
      	since := time.Now().Add(-sendFailureWindow).UnixNano() - imessage.AppleEpoch.UnixNano()
      	rows, err := w.query.Query(w.minRowID, since)
      	if err != nil {
      		w.log.Warnln("Error querying failed sends:", err)
      		return
      	}
      	defer rows.Close()
      	for rows.Next() {
      		var guid, chatGUID string
      		var code int64
      		if err = rows.Scan(&guid, &chatGUID, &code); err != nil {
      			w.log.Warnln("Error scanning failed send:", err)
      			return
      		}
      		if w.reported[guid] == code {
      			continue
      		}
      		status := &imessage.SendMessageStatus{
      			GUID:       guid,
      			ChatGUID:   chatGUID,
      			Status:     "failed",
      			Service:    imessage.ParseIdentifier(chatGUID).Service,
      			StatusCode: fmt.Sprintf("%d", code),
      			Message:    "Non distribué : Messages sur le Mac n'a pas pu l'envoyer. Renvoie-le depuis Messages (en SMS si besoin).",
      		}
      		select {
      		case w.statuses <- status:
      			w.reported[guid] = code
      			w.log.Infofln("Send of %s in %s failed in Messages.app (error %d), reporting it", guid, chatGUID, code)
      		default:
      			w.log.Warnln("Message status buffer is full, will retry failed send", guid)
      		}
      	}
      }
    GO

    ENV.append "CGO_CFLAGS", "-I#{olm_prefix}/include"
    ENV.append "CGO_LDFLAGS", "-L#{olm_prefix}/lib"
    # HEIF -> JPEG (`convert_heif` in the bridge config). Without the
    # `libheif` tag, upstream's no-heif.go still claims CanConvertHEIF and
    # every iPhone photo logs "compiled without libheif" and reaches Matrix
    # as a HEIC most clients cannot show. The pinned commit requires the Go
    # bindings v1.19.5, whose cgo no longer compiles against current libheif
    # headers (typed enums): require the bindings of the exact libheif this
    # build links against, so headers and bindings always match. They talk
    # to libheif through pkg-config (hence pkgconf at build time).
    system "go", "mod", "edit", "-require=github.com/strukturag/libheif@v#{Formula["libheif"].version}"
    system "go", "mod", "download", "github.com/strukturag/libheif"
    ldflags = "-X main.Commit=#{PINNED_COMMIT} -X main.Tag=v#{version}"
    system "go", "build", *std_go_args(ldflags:, tags: "libheif")
    # Shipped so config generators can start from the exact example that
    # matches this build, instead of fetching one from master.
    pkgshare.install "example-config.yaml"
  end

  # `brew services start mautrix-imessage` installs a user LaunchAgent with
  # KeepAlive, so the bridge survives crashes and logs out of the box. The
  # config/working dir is a fixed per-user prefix; whoever provisions the
  # bridge must create it and write config.yaml before starting the service.
  service do
    run [opt_bin/"mautrix-imessage", "-c", "#{Dir.home}/Library/Application Support/mautrix-imessage/config.yaml"]
    keep_alive true
    # launchd's default PATH is /usr/bin:/bin:/usr/sbin:/sbin: without this
    # the bridge never finds Homebrew's ffmpeg ("exec: ffmpeg: executable
    # file not found in $PATH") and voice messages stay CAF.
    environment_variables PATH: std_service_path_env
    working_dir "#{Dir.home}/Library/Application Support/mautrix-imessage"
    log_path "#{Dir.home}/Library/Application Support/mautrix-imessage/logs/stdout.log"
    error_log_path "#{Dir.home}/Library/Application Support/mautrix-imessage/logs/stderr.log"
  end

  test do
    # -g generates the appservice registration from a config — exercises the
    # real binary end to end without needing iMessage or a homeserver. The
    # bridge refuses placeholder example.com values, so swap in test ones.
    cp pkgshare/"example-config.yaml", testpath/"config.yaml"
    inreplace testpath/"config.yaml" do |s|
      s.gsub! "domain: example.com", "domain: matrix.test"
      s.gsub! "address: https://matrix.example.com", "address: https://matrix.test"
      s.gsub! 'user: "@you:example.com"', 'user: "@tester:matrix.test"'
    end
    system bin/"mautrix-imessage", "-g",
           "-c", testpath/"config.yaml",
           "-r", testpath/"registration.yaml"
    assert_path_exists testpath/"registration.yaml"
    assert_match "as_token", (testpath/"registration.yaml").read
    # Built with the libheif tag: a build that silently fell back to
    # no-heif.go would not link it.
    assert_match "libheif", shell_output("otool -L #{bin}/mautrix-imessage")
  end
end

__END__
diff --git a/commands.go b/commands.go
index ee37236..66b46de 100644
--- a/commands.go
+++ b/commands.go
@@ -41,6 +41,7 @@ func (br *IMBridge) RegisterCommands() {
 		cmdPM,
 		cmdSearchContacts,
 		cmdRefreshContacts,
+		cmdResendSMS,
 	)
 }
 
diff --git a/imessage/mac/sms_resend.go b/imessage/mac/sms_resend.go
new file mode 100644
index 0000000..466ebfa
--- /dev/null
+++ b/imessage/mac/sms_resend.go
@@ -0,0 +1,101 @@
+package mac
+
+import (
+	"errors"
+	"fmt"
+	"os"
+	"path/filepath"
+	"strings"
+
+	"go.mau.fi/mautrix-imessage/imessage"
+)
+
+// Same shape as upstream's sendMessageBuddy fallback (buddy == participant,
+// service == account), but on the SMS account: the message goes through the
+// iPhone's Text Message Forwarding, like "Send as Text Message" in Messages.
+const sendTextAsSMS = `
+on run {targetHandle, messageText}
+	tell application "Messages"
+		set smsAccount to 1st account whose service type = SMS
+		set theParticipant to a reference to participant targetHandle of smsAccount
+		send messageText to theParticipant
+	end tell
+end run
+`
+
+const sendFileAsSMS = `
+on run {targetHandle, filePath}
+	tell application "Messages"
+		set smsAccount to 1st account whose service type = SMS
+		set theParticipant to a reference to participant targetHandle of smsAccount
+		send filePath as POSIX file to theParticipant
+	end tell
+end run
+`
+
+// Own failed message in a chat: the given one, or the latest one.
+const failedOwnMessageQuery = `
+SELECT message.guid FROM message
+JOIN chat_message_join ON chat_message_join.message_id = message.ROWID
+JOIN chat              ON chat_message_join.chat_id = chat.ROWID
+WHERE chat.guid = $1 AND message.is_from_me = 1 AND message.error <> 0
+  AND ($2 = '' OR message.guid = $2)
+ORDER BY message.date DESC LIMIT 1
+`
+
+var ErrNotFailed = errors.New("ce message n'est pas en échec dans Messages")
+
+// SMSResendCandidate finds the failed message to resend (messageGUID, or
+// the latest failed one when empty) and the key the echo will be matched
+// on. Nothing is sent.
+func (mac *macOSDatabase) SMSResendCandidate(chatGUID, messageGUID string) (*imessage.Message, string, error) {
+	ident := imessage.ParseIdentifier(chatGUID)
+	if ident.IsGroup {
+		return nil, "", errors.New("renvoi en SMS : discussions de groupe non prises en charge")
+	} else if !strings.HasPrefix(ident.LocalID, "+") {
+		return nil, "", errors.New("renvoi en SMS : le correspondant n'est pas un numéro de téléphone")
+	}
+	var guid string
+	if err := mac.chatDB.QueryRow(failedOwnMessageQuery, chatGUID, messageGUID).Scan(&guid); err != nil {
+		return nil, "", ErrNotFailed
+	}
+	res, err := mac.singleMessageQuery.Query(guid)
+	if err != nil {
+		return nil, "", fmt.Errorf("lecture du message %s : %w", guid, err)
+	}
+	msgs, err := mac.scanMessages(res)
+	if err != nil || len(msgs) == 0 {
+		return nil, "", fmt.Errorf("lecture du message %s : %v", guid, err)
+	}
+	msg := msgs[0] // upstream GetMessage reads msgs[1]: wrong for a single row
+	key := msg.Text
+	if len(msg.Attachments) == 1 {
+		key = msg.Attachments[0].FileName
+	}
+	return msg, strings.TrimSpace(key), nil
+}
+
+// SendAsSMS sends the message's text and attachments again, on the SMS
+// account, to the chat's phone number.
+func (mac *macOSDatabase) SendAsSMS(msg *imessage.Message) error {
+	handle := imessage.ParseIdentifier(msg.ChatGUID).LocalID
+	if strings.TrimSpace(msg.Text) != "" {
+		if err := runOsascriptWithoutOutput(sendTextAsSMS, handle, msg.Text); err != nil {
+			return fmt.Errorf("envoi du texte en SMS : %w", err)
+		}
+	}
+	for _, att := range msg.Attachments {
+		path := att.PathOnDisk
+		if strings.HasPrefix(path, "~/") {
+			home, err := os.UserHomeDir()
+			if err != nil {
+				return err
+			}
+			path = filepath.Join(home, path[2:])
+		}
+		if err := runOsascriptWithoutOutput(sendFileAsSMS, handle, path); err != nil {
+			return fmt.Errorf("envoi de %s en SMS : %w", att.FileName, err)
+		}
+	}
+	return nil
+}
diff --git a/imessage/mac/sms_resend_test.go b/imessage/mac/sms_resend_test.go
new file mode 100644
index 0000000..7d828f7
--- /dev/null
+++ b/imessage/mac/sms_resend_test.go
@@ -0,0 +1,37 @@
+package mac
+
+import (
+	"database/sql"
+	"testing"
+)
+
+func TestFailedOwnMessageQuery(t *testing.T) {
+	db, err := sql.Open("sqlite3", ":memory:")
+	if err != nil {
+		t.Fatal(err)
+	}
+	for _, q := range []string{
+		`CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, is_from_me INT, error INT, date INT)`,
+		`CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT)`,
+		`CREATE TABLE chat_message_join (chat_id INT, message_id INT)`,
+		`INSERT INTO chat VALUES (1, 'any;-;+33600000000'), (2, 'any;-;+33611111111')`,
+		`INSERT INTO message VALUES (1,'A',1,22,10),(2,'B',1,0,20),(3,'C',1,22,30),(4,'D',0,22,40),(5,'E',1,22,50)`,
+		`INSERT INTO chat_message_join VALUES (1,1),(1,2),(1,3),(1,4),(2,5)`,
+	} {
+		if _, err = db.Exec(q); err != nil {
+			t.Fatal(q, err)
+		}
+	}
+	get := func(msg string) string {
+		var guid string
+		if err := db.QueryRow(failedOwnMessageQuery, "any;-;+33600000000", msg).Scan(&guid); err != nil {
+			return "none"
+		}
+		return guid
+	}
+	for in, want := range map[string]string{"": "C", "A": "A", "B": "none", "D": "none", "E": "none"} {
+		if got := get(in); got != want {
+			t.Errorf("%q: got %s, want %s", in, got, want)
+		}
+	}
+}
diff --git a/portal.go b/portal.go
index 8afb890..071e9fc 100644
--- a/portal.go
+++ b/portal.go
@@ -229,6 +229,8 @@ func (br *IMBridge) NewPortal(dbPortal *database.Portal) *Portal {
 type SentMessage struct {
 	EventID   id.EventID
 	Timestamp time.Time
+	// ReplacesGUID: the failed message this echo (an SMS resend) replaces.
+	ReplacesGUID string
 }
 
 type Portal struct {
@@ -1510,6 +1512,9 @@ func (portal *Portal) HandleMatrixTyping(userIDs []id.UserID) {
 }
 
 func (portal *Portal) HandleMatrixReaction(evt *event.Event) {
+	if portal.handleSMSResendReaction(evt) {
+		return
+	}
 	if !portal.bridge.IM.Capabilities().SendTapbacks {
 		portal.sendUnsupportedCheckpoint(evt, status.MsgStepRemote, errors.New("reactions are not supported"))
 		return
@@ -1688,6 +1693,9 @@ func (portal *Portal) isDuplicate(dbMessage *database.Message, msg *imessage.Mes
 		if !dedup.Timestamp.Before(msg.Time) {
 			portal.log.Warnfln("Echo for Matrix message %s has lower timestamp than expected (message: %s, expected: %s)", msg.Time.Unix(), dedup.Timestamp.Unix())
 		}
+		if dedup.ReplacesGUID != "" {
+			portal.forgetReplacedMessage(dedup.ReplacesGUID)
+		}
 		dbMessage.MXID = dedup.EventID
 		dbMessage.Timestamp = msg.Time.UnixMilli()
 		dbMessage.Insert(nil)
diff --git a/sms_resend.go b/sms_resend.go
new file mode 100644
index 0000000..b9d2016
--- /dev/null
+++ b/sms_resend.go
@@ -0,0 +1,113 @@
+package main
+
+import (
+	"fmt"
+	"strings"
+	"time"
+
+	"maunium.net/go/mautrix/bridge/commands"
+	"maunium.net/go/mautrix/event"
+	"maunium.net/go/mautrix/id"
+
+	"go.mau.fi/mautrix-imessage/imessage"
+)
+
+// Connectors that can resend a failed message as SMS (the Mac one).
+type smsResender interface {
+	SMSResendCandidate(chatGUID, messageGUID string) (*imessage.Message, string, error)
+	SendAsSMS(msg *imessage.Message) error
+}
+
+// Reacting with this on a failed message resends it as SMS. Not a tapback
+// emoji (imessage.TapbackFromEmoji), so it never reaches the contact.
+const smsResendReaction = "📱"
+
+// resendAsSMS resends the failed message behind target (or, when target is
+// not a bridged message, the latest failed one of this chat). The SMS echo
+// takes over the original event: no second message appears in Matrix.
+func (portal *Portal) resendAsSMS(target id.EventID) error {
+	resender, ok := portal.bridge.IM.(smsResender)
+	if !ok {
+		return fmt.Errorf("ce connecteur ne sait pas renvoyer en SMS")
+	}
+	var messageGUID string
+	if target != "" {
+		if dbMsg := portal.bridge.DB.Message.GetByMXID(target); dbMsg != nil && dbMsg.PortalGUID == portal.GUID {
+			messageGUID = dbMsg.GUID
+		}
+	}
+	msg, key, err := resender.SMSResendCandidate(portal.GUID, messageGUID)
+	if err != nil {
+		return err
+	}
+	dbMsg := portal.bridge.DB.Message.GetLastByGUID(portal.GUID, msg.GUID)
+	if dbMsg != nil && key != "" {
+		portal.addResendDedup(dbMsg.MXID, key, msg.GUID)
+	}
+	if err = resender.SendAsSMS(msg); err != nil {
+		portal.messageDedupLock.Lock()
+		delete(portal.messageDedup, key)
+		portal.messageDedupLock.Unlock()
+		return err
+	}
+	portal.log.Infofln("Resent failed message %s as SMS", msg.GUID)
+	return nil
+}
+
+func (portal *Portal) addResendDedup(eventID id.EventID, key, oldGUID string) {
+	if portal.messageDedup == nil {
+		return
+	}
+	portal.messageDedupLock.Lock()
+	portal.messageDedup[key] = SentMessage{EventID: eventID, Timestamp: time.Now().Add(-10 * time.Second), ReplacesGUID: oldGUID}
+	portal.messageDedupLock.Unlock()
+}
+
+// forgetReplacedMessage drops the failed row so the SMS echo can take its
+// Matrix event (message.mxid is UNIQUE).
+func (portal *Portal) forgetReplacedMessage(guid string) {
+	if _, err := portal.bridge.DB.Exec("DELETE FROM message WHERE portal_guid=$1 AND guid=$2", portal.GUID, guid); err != nil {
+		portal.log.Warnfln("Failed to forget replaced message %s: %v", guid, err)
+	}
+}
+
+func (portal *Portal) sendResendNotice(text string) {
+	intent := portal.bridge.Bot
+	if !portal.Encrypted {
+		intent = portal.MainIntent()
+	}
+	_, _ = portal.sendMessage(intent, event.EventMessage, event.MessageEventContent{MsgType: event.MsgNotice, Body: text}, map[string]interface{}{}, 0)
+}
+
+// handleSMSResendReaction is called before tapback handling.
+func (portal *Portal) handleSMSResendReaction(evt *event.Event) bool {
+	reaction, ok := evt.Content.Parsed.(*event.ReactionEventContent)
+	if !ok || strings.TrimSuffix(reaction.RelatesTo.Key, "️") != smsResendReaction {
+		return false
+	}
+	if err := portal.resendAsSMS(reaction.RelatesTo.EventID); err != nil {
+		portal.sendResendNotice("⚠ Renvoi en SMS impossible : " + err.Error())
+	} else {
+		portal.sendResendNotice("📱 Renvoyé en SMS.")
+	}
+	return true
+}
+
+var cmdResendSMS = &commands.FullHandler{
+	Func: wrapCommand(fnResendSMS),
+	Name: "sms",
+	Help: commands.HelpMeta{
+		Section:     HelpSectionManagingPortals,
+		Description: "Renvoie en SMS le message en échec auquel on répond (sinon le dernier en échec).",
+	},
+	RequiresPortal: true,
+	RequiresLogin:  false,
+}
+
+func fnResendSMS(ce *WrappedCommandEvent) {
+	if err := ce.Portal.resendAsSMS(ce.ReplyTo); err != nil {
+		ce.Reply("Renvoi en SMS impossible : %s", err)
+	} else {
+		ce.Reply("📱 Renvoyé en SMS.")
+	}
+}
diff --git a/config/upgrade.go b/config/upgrade.go
index 21e8593..78da8d9 100644
--- a/config/upgrade.go
+++ b/config/upgrade.go
@@ -39,6 +39,7 @@ func DoUpgrade(helper *up.Helper) {
 	helper.Copy(up.Str, "imessage", "unix_socket")
 	helper.Copy(up.Int, "imessage", "ping_interval_seconds")
 	helper.Copy(up.Bool, "imessage", "delete_media_after_upload")
+	helper.Copy(up.Bool, "imessage", "mark_read_in_messages")
 	helper.Copy(up.Str|up.Null, "imessage", "bluebubbles_url")
 	helper.Copy(up.Str|up.Null, "imessage", "bluebubbles_password")
 
diff --git a/example-config.yaml b/example-config.yaml
index 0097a3a..58baf9e 100644
--- a/example-config.yaml
+++ b/example-config.yaml
@@ -86,6 +86,11 @@ imessage:
     ping_interval_seconds: 15
     # Should media on disk be deleted after bridging to Matrix?
     delete_media_after_upload: false
+    # Mac connector: when you read a conversation on Matrix (m.read or
+    # m.read.private), open it in Messages.app so that Messages marks it read
+    # and iCloud clears it on your other Apple devices. Only one-to-one
+    # conversations, and only when Messages still shows them unread.
+    mark_read_in_messages: true
 
     bluebubbles_url:
     bluebubbles_password:
diff --git a/imessage/interface.go b/imessage/interface.go
index 45e96eb..719002b 100644
--- a/imessage/interface.go
+++ b/imessage/interface.go
@@ -152,6 +152,8 @@ type PlatformConfig struct {
 
 	DeleteMediaAfterUpload bool `yaml:"delete_media_after_upload"`
 
+	MarkReadInMessages bool `yaml:"mark_read_in_messages"`
+
 	BlueBubblesURL      string `yaml:"bluebubbles_url"`
 	BlueBubblesPassword string `yaml:"bluebubbles_password"`
 }
diff --git a/imessage/mac/markread/markread.go b/imessage/mac/markread/markread.go
new file mode 100644
index 0000000..dbf68f1
--- /dev/null
+++ b/imessage/mac/markread/markread.go
@@ -0,0 +1,396 @@
+// Package markread marks a conversation read in Messages.app on this Mac
+// when its owner read it on Matrix (Hublot, Element…).
+//
+// Messages has no scriptable "mark as read", and writing chat.db does not
+// sync. What does sync is a conversation shown in Messages: Messages marks it
+// read and iCloud carries the read state to the other Apple devices (the
+// iPhone's badge goes away). So the marker opens the conversation in
+// Messages, in the background first, then, if that did not mark it read,
+// brought to the front for a moment before the previous app is given the
+// front back.
+//
+// Only one-to-one conversations: the imessage: URL takes one handle (a phone
+// number or an e-mail address) and Messages has no URL nor scriptable command
+// that shows a group conversation.
+//
+// Requests are coalesced per handle and handled one at a time by Run: a burst
+// of receipts never opens Messages several times at once, and a conversation
+// Messages already shows as read is never opened.
+//
+// Logs carry counts only, never a handle, a chat GUID or a name.
+package markread
+
+import (
+	"context"
+	"strings"
+	"sync"
+	"time"
+)
+
+// Bundle identifiers the marker needs to recognise.
+const (
+	MessagesBundleID    = "com.apple.MobileSMS"
+	loginWindowBundleID = "com.apple.loginwindow"
+)
+
+// Messages is what the marker needs from Messages.app and the window server.
+// The real one (System) shells out to open(1) and lsappinfo(1); tests use a
+// fake, so a test never opens anything.
+type Messages interface {
+	// Running tells whether Messages.app is running.
+	Running(ctx context.Context) bool
+	// LaunchHidden launches Messages.app hidden and in the background.
+	LaunchHidden(ctx context.Context) error
+	// Open opens the URL in Messages.app; background leaves the front app
+	// where it is.
+	Open(ctx context.Context, url string, background bool) error
+	// Frontmost returns the bundle identifier of the front app, "" if unknown.
+	Frontmost(ctx context.Context) string
+	// Activate brings the app with that bundle identifier to the front.
+	Activate(ctx context.Context, bundleID string) error
+}
+
+// UnreadFunc counts the incoming messages Messages still shows as unread in
+// the one-to-one conversations with this handle.
+type UnreadFunc func(ctx context.Context, handle string) (int, error)
+
+// Logger receives one line per batch, with counts only.
+type Logger func(format string, args ...any)
+
+// Timing of the marker. Zero values take the defaults below.
+type Timing struct {
+	// Debounce: quiet time after the last request before a batch starts, so
+	// that a burst of receipts makes one batch.
+	Debounce time.Duration
+	// MaxWait: a continuous stream of requests still starts a batch after
+	// this long.
+	MaxWait time.Duration
+	// Gap between two conversations of a batch.
+	Gap time.Duration
+	// Poll: how often chat.db is reread while waiting for Messages.
+	Poll time.Duration
+	// LaunchWait: how long to wait for Messages to start.
+	LaunchWait time.Duration
+	// BackgroundWait / ForegroundWait: how long Messages gets to mark the
+	// conversation read after a background / foreground open.
+	BackgroundWait time.Duration
+	ForegroundWait time.Duration
+	// RetryAfter: a conversation still unread after both attempts is left
+	// alone this long (stale unread rows must not reopen Messages on every
+	// receipt).
+	RetryAfter time.Duration
+}
+
+// DefaultTiming is the timing used in production.
+var DefaultTiming = Timing{
+	Debounce:       2 * time.Second,
+	MaxWait:        10 * time.Second,
+	Gap:            time.Second,
+	Poll:           250 * time.Millisecond,
+	LaunchWait:     10 * time.Second,
+	BackgroundWait: 3 * time.Second,
+	ForegroundWait: 4 * time.Second,
+	RetryAfter:     10 * time.Minute,
+}
+
+func (t Timing) withDefaults() Timing {
+	d := DefaultTiming
+	set := func(v *time.Duration, def time.Duration) {
+		if *v <= 0 {
+			*v = def
+		}
+	}
+	set(&t.Debounce, d.Debounce)
+	set(&t.MaxWait, d.MaxWait)
+	set(&t.Gap, d.Gap)
+	set(&t.Poll, d.Poll)
+	set(&t.LaunchWait, d.LaunchWait)
+	set(&t.BackgroundWait, d.BackgroundWait)
+	set(&t.ForegroundWait, d.ForegroundWait)
+	set(&t.RetryAfter, d.RetryAfter)
+	return t
+}
+
+// Stats counts what a batch did. Never any identifier.
+type Stats struct {
+	Requested   int // conversations in the batch
+	AlreadyRead int // nothing unread in Messages: not opened
+	Background  int // marked read by a background open
+	Foreground  int // marked read once brought to the front
+	StillUnread int // still unread after both attempts
+	Cooldown    int // skipped: still unread at a recent attempt
+	Errors      int // chat.db or open(1) failed
+	Groups      int // group conversations received since the last batch (not handled)
+}
+
+// Marker queues conversations to mark read and handles them one at a time.
+type Marker struct {
+	messages Messages
+	unread   UnreadFunc
+	log      Logger
+	timing   Timing
+	now      func() time.Time
+
+	mu       sync.Mutex
+	pending  []string            // handles, in request order
+	queued   map[string]struct{} // same handles, for coalescing
+	groups   int
+	cooldown map[string]time.Time // handle -> no new attempt before
+	wake     chan struct{}
+
+	// OnBatch, if set, receives each batch's counts (tests).
+	OnBatch func(Stats)
+}
+
+// New returns a marker. Call Run in its own goroutine.
+func New(messages Messages, unread UnreadFunc, log Logger, timing Timing) *Marker {
+	if log == nil {
+		log = func(string, ...any) {}
+	}
+	return &Marker{
+		messages: messages,
+		unread:   unread,
+		log:      log,
+		timing:   timing.withDefaults(),
+		now:      time.Now,
+		queued:   make(map[string]struct{}),
+		cooldown: make(map[string]time.Time),
+		wake:     make(chan struct{}, 1),
+	}
+}
+
+// HandleFor returns the handle of a one-to-one chat GUID ("iMessage;-;+33…",
+// "SMS;-;…", "any;-;…" since macOS merges iMessage and SMS): an international
+// phone number or an e-mail address. Groups ("…;+;…") and anything else (short
+// codes, business chats) are refused.
+func HandleFor(chatGUID string) (string, bool) {
+	parts := strings.SplitN(chatGUID, ";", 3)
+	if len(parts) != 3 || parts[1] != "-" {
+		return "", false
+	}
+	handle := parts[2]
+	if isPhone(handle) || isEmail(handle) {
+		return handle, true
+	}
+	return "", false
+}
+
+// IsGroup tells whether a chat GUID is a group conversation.
+func IsGroup(chatGUID string) bool {
+	parts := strings.SplitN(chatGUID, ";", 3)
+	return len(parts) == 3 && parts[1] == "+"
+}
+
+func isPhone(s string) bool {
+	if len(s) < 4 || len(s) > 16 || s[0] != '+' {
+		return false
+	}
+	for _, c := range s[1:] {
+		if c < '0' || c > '9' {
+			return false
+		}
+	}
+	return true
+}
+
+func isEmail(s string) bool {
+	at := strings.IndexByte(s, '@')
+	if at <= 0 || at == len(s)-1 || strings.Count(s, "@") != 1 || len(s) > 254 {
+		return false
+	}
+	for _, c := range s {
+		switch {
+		case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9':
+		case strings.ContainsRune("@.+-_%", c):
+		default:
+			return false
+		}
+	}
+	return true
+}
+
+// URLFor is the URL that shows the conversation with this handle in Messages.
+func URLFor(handle string) string {
+	return "imessage:" + handle
+}
+
+// Request queues the conversation of this chat GUID. It returns false when
+// the conversation cannot be marked (group, unsupported handle).
+func (m *Marker) Request(chatGUID string) bool {
+	handle, ok := HandleFor(chatGUID)
+	m.mu.Lock()
+	if !ok {
+		if IsGroup(chatGUID) {
+			m.groups++
+		}
+		m.mu.Unlock()
+		return false
+	}
+	if _, dup := m.queued[handle]; !dup {
+		m.queued[handle] = struct{}{}
+		m.pending = append(m.pending, handle)
+	}
+	m.mu.Unlock()
+	select {
+	case m.wake <- struct{}{}:
+	default:
+	}
+	return true
+}
+
+// Run handles queued conversations until ctx ends. Only one Run per marker:
+// that is what makes opens sequential.
+func (m *Marker) Run(ctx context.Context) {
+	for {
+		select {
+		case <-ctx.Done():
+			return
+		case <-m.wake:
+		}
+		if !m.debounce(ctx) {
+			return
+		}
+		m.runBatch(ctx)
+	}
+}
+
+// debounce waits until requests stop for Debounce, or MaxWait at most.
+func (m *Marker) debounce(ctx context.Context) bool {
+	deadline := time.NewTimer(m.timing.MaxWait)
+	defer deadline.Stop()
+	quiet := time.NewTimer(m.timing.Debounce)
+	defer quiet.Stop()
+	for {
+		select {
+		case <-ctx.Done():
+			return false
+		case <-deadline.C:
+			return true
+		case <-quiet.C:
+			return true
+		case <-m.wake:
+			if !quiet.Stop() {
+				<-quiet.C
+			}
+			quiet.Reset(m.timing.Debounce)
+		}
+	}
+}
+
+func (m *Marker) take() ([]string, int) {
+	m.mu.Lock()
+	defer m.mu.Unlock()
+	batch := m.pending
+	groups := m.groups
+	m.pending = nil
+	m.groups = 0
+	m.queued = make(map[string]struct{})
+	return batch, groups
+}
+
+func (m *Marker) runBatch(ctx context.Context) {
+	batch, groups := m.take()
+	stats := Stats{Requested: len(batch), Groups: groups}
+	for i, handle := range batch {
+		if ctx.Err() != nil {
+			break
+		}
+		if i > 0 && !sleep(ctx, m.timing.Gap) {
+			break
+		}
+		m.mark(ctx, handle, &stats)
+	}
+	if stats.Requested > 0 || stats.Groups > 0 {
+		m.log("Marquage lu dans Messages : %d conversation(s) demandée(s), %d déjà lue(s), "+
+			"%d lue(s) en arrière-plan, %d lue(s) au premier plan, %d restée(s) non lue(s), "+
+			"%d en attente après un échec récent, %d erreur(s), %d groupe(s) non pris en charge",
+			stats.Requested, stats.AlreadyRead, stats.Background, stats.Foreground,
+			stats.StillUnread, stats.Cooldown, stats.Errors, stats.Groups)
+	}
+	if m.OnBatch != nil {
+		m.OnBatch(stats)
+	}
+}
+
+func (m *Marker) mark(ctx context.Context, handle string, stats *Stats) {
+	if until, ok := m.cooldown[handle]; ok {
+		if m.now().Before(until) {
+			stats.Cooldown++
+			return
+		}
+		delete(m.cooldown, handle)
+	}
+	n, err := m.unread(ctx, handle)
+	if err != nil {
+		stats.Errors++
+		return
+	}
+	if n == 0 {
+		stats.AlreadyRead++
+		return
+	}
+	if !m.messages.Running(ctx) {
+		if err = m.messages.LaunchHidden(ctx); err != nil {
+			stats.Errors++
+			return
+		}
+		m.waitFor(ctx, m.timing.LaunchWait, func() bool { return m.messages.Running(ctx) })
+	}
+	url := URLFor(handle)
+	if err = m.messages.Open(ctx, url, true); err != nil {
+		stats.Errors++
+		return
+	}
+	if m.waitRead(ctx, handle, m.timing.BackgroundWait) {
+		stats.Background++
+		return
+	}
+	// Not marked from the background: show it for a moment, then give the
+	// front back. Not after the login window (screen locked): the session
+	// shows it again by itself.
+	previous := m.messages.Frontmost(ctx)
+	err = m.messages.Open(ctx, url, false)
+	read := err == nil && m.waitRead(ctx, handle, m.timing.ForegroundWait)
+	if previous != "" && previous != MessagesBundleID && previous != loginWindowBundleID {
+		_ = m.messages.Activate(ctx, previous)
+	}
+	switch {
+	case err != nil:
+		stats.Errors++
+	case read:
+		stats.Foreground++
+	default:
+		stats.StillUnread++
+		m.cooldown[handle] = m.now().Add(m.timing.RetryAfter)
+	}
+}
+
+func (m *Marker) waitRead(ctx context.Context, handle string, d time.Duration) bool {
+	return m.waitFor(ctx, d, func() bool {
+		n, err := m.unread(ctx, handle)
+		return err == nil && n == 0
+	})
+}
+
+func (m *Marker) waitFor(ctx context.Context, d time.Duration, cond func() bool) bool {
+	deadline := m.now().Add(d)
+	for {
+		if cond() {
+			return true
+		}
+		if !m.now().Before(deadline) || !sleep(ctx, m.timing.Poll) {
+			return false
+		}
+	}
+}
+
+func sleep(ctx context.Context, d time.Duration) bool {
+	t := time.NewTimer(d)
+	defer t.Stop()
+	select {
+	case <-ctx.Done():
+		return false
+	case <-t.C:
+		return true
+	}
+}
diff --git a/imessage/mac/markread/markread_test.go b/imessage/mac/markread/markread_test.go
new file mode 100644
index 0000000..d8389e8
--- /dev/null
+++ b/imessage/mac/markread/markread_test.go
@@ -0,0 +1,350 @@
+package markread
+
+import (
+	"context"
+	"errors"
+	"fmt"
+	"strings"
+	"sync"
+	"testing"
+	"time"
+)
+
+// fakeMessages stands in for Messages.app: nothing is ever opened.
+type fakeMessages struct {
+	mu        sync.Mutex
+	unread    map[string]int // handle -> unread count, as chat.db would say
+	running   bool
+	front     string
+	markOnBG  bool // a background open marks the conversation read
+	markOnFG  bool // a foreground open marks it read
+	openErr   error
+	opens     []string // "bg:<url>" / "fg:<url>"
+	launches  int
+	activated []string
+	inFlight  int
+	maxFlight int
+}
+
+func newFake() *fakeMessages {
+	return &fakeMessages{unread: map[string]int{}, running: true, front: "com.example.editor", markOnBG: true}
+}
+
+func (f *fakeMessages) Running(context.Context) bool {
+	f.mu.Lock()
+	defer f.mu.Unlock()
+	return f.running
+}
+
+func (f *fakeMessages) LaunchHidden(context.Context) error {
+	f.mu.Lock()
+	defer f.mu.Unlock()
+	f.launches++
+	f.running = true
+	return nil
+}
+
+func (f *fakeMessages) Open(_ context.Context, url string, background bool) error {
+	f.mu.Lock()
+	f.inFlight++
+	if f.inFlight > f.maxFlight {
+		f.maxFlight = f.inFlight
+	}
+	f.mu.Unlock()
+	time.Sleep(2 * time.Millisecond) // overlap would show here
+	f.mu.Lock()
+	defer f.mu.Unlock()
+	f.inFlight--
+	if f.openErr != nil {
+		return f.openErr
+	}
+	handle := strings.TrimPrefix(url, "imessage:")
+	if background {
+		f.opens = append(f.opens, "bg:"+url)
+		if f.markOnBG {
+			f.unread[handle] = 0
+		}
+	} else {
+		f.opens = append(f.opens, "fg:"+url)
+		f.front = MessagesBundleID
+		if f.markOnFG {
+			f.unread[handle] = 0
+		}
+	}
+	return nil
+}
+
+func (f *fakeMessages) Frontmost(context.Context) string {
+	f.mu.Lock()
+	defer f.mu.Unlock()
+	return f.front
+}
+
+func (f *fakeMessages) Activate(_ context.Context, bundleID string) error {
+	f.mu.Lock()
+	defer f.mu.Unlock()
+	f.activated = append(f.activated, bundleID)
+	f.front = bundleID
+	return nil
+}
+
+func (f *fakeMessages) count(_ context.Context, handle string) (int, error) {
+	f.mu.Lock()
+	defer f.mu.Unlock()
+	return f.unread[handle], nil
+}
+
+func (f *fakeMessages) snapshot() (opens, activated []string, launches, maxFlight int) {
+	f.mu.Lock()
+	defer f.mu.Unlock()
+	return append([]string(nil), f.opens...), append([]string(nil), f.activated...), f.launches, f.maxFlight
+}
+
+var fastTiming = Timing{
+	Debounce:       20 * time.Millisecond,
+	MaxWait:        200 * time.Millisecond,
+	Gap:            time.Millisecond,
+	Poll:           time.Millisecond,
+	LaunchWait:     20 * time.Millisecond,
+	BackgroundWait: 15 * time.Millisecond,
+	ForegroundWait: 15 * time.Millisecond,
+	RetryAfter:     time.Hour,
+}
+
+// start runs a marker on the fake and returns a function waiting for the
+// next batch's counts.
+func start(t *testing.T, f *fakeMessages, unread UnreadFunc) (*Marker, func() Stats) {
+	t.Helper()
+	if unread == nil {
+		unread = f.count
+	}
+	m := New(f, unread, nil, fastTiming)
+	batches := make(chan Stats, 16)
+	m.OnBatch = func(s Stats) { batches <- s }
+	ctx, cancel := context.WithCancel(context.Background())
+	t.Cleanup(cancel)
+	go m.Run(ctx)
+	return m, func() Stats {
+		t.Helper()
+		select {
+		case s := <-batches:
+			return s
+		case <-time.After(2 * time.Second):
+			t.Fatal("no batch")
+			return Stats{}
+		}
+	}
+}
+
+func TestHandleFor(t *testing.T) {
+	cases := []struct {
+		guid, handle string
+		ok           bool
+	}{
+		{"iMessage;-;+33600000000", "+33600000000", true},
+		{"SMS;-;+33600000000", "+33600000000", true},
+		{"any;-;+15555550100", "+15555550100", true},
+		{"iMessage;-;someone@example.com", "someone@example.com", true},
+		{"iMessage;-;first.last+tag@example.co.uk", "first.last+tag@example.co.uk", true},
+		{"iMessage;+;chat123456789", "", false}, // group
+		{"SMS;-;36179", "", false},              // short code
+		{"SMS;-;0600000000", "", false},         // not international
+		{"iMessage;-;+33 6 00", "", false},      // spaces
+		{"iMessage;-;a@b@c", "", false},         // two @
+		{"iMessage;-;\"x\"@example.com", "", false},
+		{"iMessage;-;urn:biz:1234", "", false},
+		{"", "", false},
+		{"garbage", "", false},
+	}
+	for _, c := range cases {
+		handle, ok := HandleFor(c.guid)
+		if handle != c.handle || ok != c.ok {
+			t.Errorf("HandleFor(%q) = %q, %v; want %q, %v", c.guid, handle, ok, c.handle, c.ok)
+		}
+	}
+	if got := URLFor("+33600000000"); got != "imessage:+33600000000" {
+		t.Errorf("URLFor = %q", got)
+	}
+}
+
+func TestNothingUnreadNeverOpens(t *testing.T) {
+	f := newFake()
+	m, next := start(t, f, nil)
+	m.Request("iMessage;-;+33600000000")
+	s := next()
+	opens, _, _, _ := f.snapshot()
+	if len(opens) != 0 || s.AlreadyRead != 1 {
+		t.Fatalf("opens=%v stats=%+v", opens, s)
+	}
+}
+
+func TestBackgroundOpenEnough(t *testing.T) {
+	f := newFake()
+	f.unread["+33600000000"] = 3
+	m, next := start(t, f, nil)
+	m.Request("iMessage;-;+33600000000")
+	s := next()
+	opens, activated, _, _ := f.snapshot()
+	if len(opens) != 1 || opens[0] != "bg:imessage:+33600000000" || len(activated) != 0 || s.Background != 1 {
+		t.Fatalf("opens=%v activated=%v stats=%+v", opens, activated, s)
+	}
+}
+
+func TestForegroundFallbackGivesFrontBack(t *testing.T) {
+	f := newFake()
+	f.markOnBG, f.markOnFG = false, true
+	f.unread["a@example.com"] = 1
+	m, next := start(t, f, nil)
+	m.Request("iMessage;-;a@example.com")
+	s := next()
+	opens, activated, _, _ := f.snapshot()
+	if len(opens) != 2 || opens[0] != "bg:imessage:a@example.com" || opens[1] != "fg:imessage:a@example.com" {
+		t.Fatalf("opens=%v", opens)
+	}
+	if len(activated) != 1 || activated[0] != "com.example.editor" || s.Foreground != 1 {
+		t.Fatalf("activated=%v stats=%+v", activated, s)
+	}
+}
+
+func TestLockedScreenNotReactivated(t *testing.T) {
+	f := newFake()
+	f.markOnBG, f.markOnFG = false, true
+	f.front = loginWindowBundleID
+	f.unread["+33600000000"] = 1
+	m, next := start(t, f, nil)
+	m.Request("any;-;+33600000000")
+	next()
+	_, activated, _, _ := f.snapshot()
+	if len(activated) != 0 {
+		t.Fatalf("activated=%v", activated)
+	}
+}
+
+func TestBurstCoalescedAndSequential(t *testing.T) {
+	f := newFake()
+	f.markOnBG, f.markOnFG = false, true // two opens each: more chances to overlap
+	f.unread["+33600000001"] = 1
+	f.unread["+33600000002"] = 2
+	m, next := start(t, f, nil)
+	var wg sync.WaitGroup
+	for i := 0; i < 20; i++ {
+		wg.Add(1)
+		go func(i int) {
+			defer wg.Done()
+			switch i % 3 {
+			case 0:
+				m.Request("iMessage;-;+33600000001")
+			case 1:
+				m.Request("SMS;-;+33600000001") // same person, other service
+			default:
+				m.Request("any;-;+33600000002")
+			}
+		}(i)
+	}
+	wg.Wait()
+	s := next()
+	opens, _, _, maxFlight := f.snapshot()
+	if s.Requested != 2 || s.Foreground != 2 {
+		t.Fatalf("stats=%+v", s)
+	}
+	if len(opens) != 4 {
+		t.Fatalf("opens=%v", opens)
+	}
+	if maxFlight != 1 {
+		t.Fatalf("%d opens at the same time", maxFlight)
+	}
+}
+
+func TestGroupsNotHandled(t *testing.T) {
+	f := newFake()
+	m, next := start(t, f, nil)
+	if m.Request("iMessage;+;chat123") {
+		t.Fatal("group accepted")
+	}
+	m.Request("iMessage;-;+33600000000") // a batch to report the group count
+	s := next()
+	if s.Groups != 1 || s.Requested != 1 {
+		t.Fatalf("stats=%+v", s)
+	}
+	opens, _, _, _ := f.snapshot()
+	if len(opens) != 0 {
+		t.Fatalf("opens=%v", opens)
+	}
+}
+
+func TestStillUnreadCoolsDown(t *testing.T) {
+	f := newFake()
+	f.markOnBG, f.markOnFG = false, false
+	f.unread["+33600000000"] = 1
+	m, next := start(t, f, nil)
+	m.Request("iMessage;-;+33600000000")
+	if s := next(); s.StillUnread != 1 {
+		t.Fatalf("stats=%+v", s)
+	}
+	m.Request("iMessage;-;+33600000000")
+	if s := next(); s.Cooldown != 1 {
+		t.Fatalf("stats=%+v", s)
+	}
+	opens, _, _, _ := f.snapshot()
+	if len(opens) != 2 { // bg + fg of the first attempt only
+		t.Fatalf("opens=%v", opens)
+	}
+}
+
+func TestLaunchesMessagesHiddenWhenNotRunning(t *testing.T) {
+	f := newFake()
+	f.running = false
+	f.unread["+33600000000"] = 1
+	m, next := start(t, f, nil)
+	m.Request("iMessage;-;+33600000000")
+	next()
+	opens, _, launches, _ := f.snapshot()
+	if launches != 1 || len(opens) != 1 {
+		t.Fatalf("launches=%d opens=%v", launches, opens)
+	}
+}
+
+func TestChatDBErrorDoesNotOpen(t *testing.T) {
+	f := newFake()
+	m, next := start(t, f, func(context.Context, string) (int, error) {
+		return 0, errors.New("database is locked")
+	})
+	m.Request("iMessage;-;+33600000000")
+	s := next()
+	opens, _, _, _ := f.snapshot()
+	if s.Errors != 1 || len(opens) != 0 {
+		t.Fatalf("stats=%+v opens=%v", s, opens)
+	}
+}
+
+func TestLogHasCountsOnly(t *testing.T) {
+	f := newFake()
+	f.unread["+33600000000"] = 1
+	var lines []string
+	var mu sync.Mutex
+	m := New(f, f.count, func(format string, args ...any) {
+		mu.Lock()
+		defer mu.Unlock()
+		lines = append(lines, strings.TrimSpace(sprintf(format, args...)))
+	}, fastTiming)
+	done := make(chan struct{})
+	m.OnBatch = func(Stats) { close(done) }
+	ctx, cancel := context.WithCancel(context.Background())
+	defer cancel()
+	go m.Run(ctx)
+	m.Request("iMessage;-;+33600000000")
+	m.Request("iMessage;+;chat987")
+	<-done
+	mu.Lock()
+	defer mu.Unlock()
+	if len(lines) != 1 {
+		t.Fatalf("lines=%v", lines)
+	}
+	for _, secret := range []string{"+33", "chat987", "imessage:", "iMessage;"} {
+		if strings.Contains(lines[0], secret) {
+			t.Fatalf("log line leaks %q: %s", secret, lines[0])
+		}
+	}
+}
+
+func sprintf(format string, args ...any) string { return fmt.Sprintf(format, args...) }
diff --git a/imessage/mac/markread/system.go b/imessage/mac/markread/system.go
new file mode 100644
index 0000000..5edc96d
--- /dev/null
+++ b/imessage/mac/markread/system.go
@@ -0,0 +1,104 @@
+package markread
+
+import (
+	"context"
+	"database/sql"
+	"os/exec"
+	"regexp"
+	"time"
+)
+
+// UnreadWindow: older unread rows are ignored. Messages sometimes keeps a
+// stale is_read=0 on an old row; opening the conversation would not clear it,
+// and it must not reopen Messages on every receipt.
+const UnreadWindow = 30 * 24 * time.Hour
+
+// appleEpoch is the origin of chat.db dates (nanoseconds since 2001-01-01).
+var appleEpoch = time.Date(2001, 1, 1, 0, 0, 0, 0, time.UTC)
+
+// Incoming messages still unread in the one-to-one conversations with a
+// handle. style 45 = one-to-one (43 = group); every chat row of the handle
+// counts (iMessage, SMS, and the "any" chat of recent macOS). Plain messages
+// only (item_type 0, no tapback/reaction row).
+const unreadQuery = `
+SELECT COUNT(*)
+FROM message
+JOIN chat_message_join ON chat_message_join.message_id = message.ROWID
+JOIN chat              ON chat_message_join.chat_id = chat.ROWID
+WHERE chat.chat_identifier = $1 AND chat.style = 45
+  AND message.is_from_me = 0 AND message.is_read = 0
+  AND message.item_type = 0 AND message.associated_message_type = 0
+  AND message.date > $2
+`
+
+// ChatDBUnread counts unread messages in chat.db. db must be opened
+// read-only (file:…?mode=ro): the marker never writes chat.db.
+func ChatDBUnread(db *sql.DB) UnreadFunc {
+	return func(ctx context.Context, handle string) (int, error) {
+		since := time.Now().Add(-UnreadWindow).Sub(appleEpoch).Nanoseconds()
+		var n int
+		err := db.QueryRowContext(ctx, unreadQuery, handle, since).Scan(&n)
+		return n, err
+	}
+}
+
+// System drives the real Messages.app through open(1) and lsappinfo(1):
+// neither needs an Automation (AppleScript) nor an Accessibility grant.
+type System struct{}
+
+const commandTimeout = 15 * time.Second
+
+func run(ctx context.Context, name string, args ...string) ([]byte, error) {
+	ctx, cancel := context.WithTimeout(ctx, commandTimeout)
+	defer cancel()
+	return exec.CommandContext(ctx, name, args...).Output()
+}
+
+func (System) Running(ctx context.Context) bool {
+	_, err := run(ctx, "/usr/bin/pgrep", "-xq", "Messages")
+	return err == nil
+}
+
+func (System) LaunchHidden(ctx context.Context) error {
+	// -g: stay in the background, -j: launch hidden.
+	_, err := run(ctx, "/usr/bin/open", "-g", "-j", "-b", MessagesBundleID)
+	return err
+}
+
+func (System) Open(ctx context.Context, url string, background bool) error {
+	args := []string{url}
+	if background {
+		args = append([]string{"-g"}, args...)
+	}
+	_, err := run(ctx, "/usr/bin/open", args...)
+	return err
+}
+
+var bundleIDLine = regexp.MustCompile(`bundleID="([^"]+)"`)
+
+func (System) Frontmost(ctx context.Context) string {
+	asn, err := run(ctx, "/usr/bin/lsappinfo", "front")
+	if err != nil || len(asn) == 0 {
+		return ""
+	}
+	out, err := run(ctx, "/usr/bin/lsappinfo", "info", "-only", "bundleid", string(trimSpace(asn)))
+	if err != nil {
+		return ""
+	}
+	if m := bundleIDLine.FindSubmatch(out); m != nil {
+		return string(m[1])
+	}
+	return ""
+}
+
+func (System) Activate(ctx context.Context, bundleID string) error {
+	_, err := run(ctx, "/usr/bin/open", "-b", bundleID)
+	return err
+}
+
+func trimSpace(b []byte) []byte {
+	for len(b) > 0 && (b[len(b)-1] == '\n' || b[len(b)-1] == ' ') {
+		b = b[:len(b)-1]
+	}
+	return b
+}
diff --git a/imessage/mac/markread/system_test.go b/imessage/mac/markread/system_test.go
new file mode 100644
index 0000000..8c88706
--- /dev/null
+++ b/imessage/mac/markread/system_test.go
@@ -0,0 +1,61 @@
+package markread
+
+import (
+	"context"
+	"database/sql"
+	"testing"
+	"time"
+
+	_ "github.com/mattn/go-sqlite3"
+)
+
+// The unread query on a minimal copy of the chat.db schema (never the real one).
+func TestChatDBUnread(t *testing.T) {
+	db, err := sql.Open("sqlite3", ":memory:")
+	if err != nil {
+		t.Fatal(err)
+	}
+	defer db.Close()
+	db.SetMaxOpenConns(1)
+	for _, q := range []string{
+		`CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, chat_identifier TEXT, style INTEGER)`,
+		`CREATE TABLE message (ROWID INTEGER PRIMARY KEY, is_from_me INTEGER, is_read INTEGER, item_type INTEGER, associated_message_type INTEGER, date INTEGER)`,
+		`CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER)`,
+		`INSERT INTO chat VALUES (1, 'iMessage;-;+33600000000', '+33600000000', 45),
+		                        (2, 'SMS;-;+33600000000', '+33600000000', 45),
+		                        (3, 'iMessage;+;chat1', 'chat1', 43),
+		                        (4, 'iMessage;-;+33600000009', '+33600000009', 45)`,
+	} {
+		if _, err = db.Exec(q); err != nil {
+			t.Fatal(err)
+		}
+	}
+	now := time.Now().Sub(appleEpoch).Nanoseconds()
+	old := time.Now().Add(-2 * UnreadWindow).Sub(appleEpoch).Nanoseconds()
+	add := func(chat, fromMe, read, itemType, assoc int, date int64) {
+		res, err := db.Exec(`INSERT INTO message (is_from_me, is_read, item_type, associated_message_type, date) VALUES (?, ?, ?, ?, ?)`,
+			fromMe, read, itemType, assoc, date)
+		if err != nil {
+			t.Fatal(err)
+		}
+		id, _ := res.LastInsertId()
+		if _, err = db.Exec(`INSERT INTO chat_message_join VALUES (?, ?)`, chat, id); err != nil {
+			t.Fatal(err)
+		}
+	}
+	add(1, 0, 0, 0, 0, now)    // counted
+	add(2, 0, 0, 0, 0, now)    // counted: same person, SMS chat
+	add(1, 0, 1, 0, 0, now)    // read
+	add(1, 1, 0, 0, 0, now)    // mine
+	add(1, 0, 0, 0, 2000, now) // tapback
+	add(1, 0, 0, 1, 0, now)    // group event
+	add(1, 0, 0, 0, 0, old)    // stale
+	add(3, 0, 0, 0, 0, now)    // group chat
+	count := ChatDBUnread(db)
+	if n, err := count(context.Background(), "+33600000000"); err != nil || n != 2 {
+		t.Fatalf("n=%d err=%v", n, err)
+	}
+	if n, err := count(context.Background(), "+33600000009"); err != nil || n != 0 {
+		t.Fatalf("n=%d err=%v", n, err)
+	}
+}
diff --git a/main.go b/main.go
index 9a0a99c..e48a2be 100644
--- a/main.go
+++ b/main.go
@@ -226,6 +226,8 @@ func (br *IMBridge) Init() {
 		br.ProtocolName = "iMessage (Backfill)"
 	}
 
+	br.initMarkRead()
+
 	br.IMHandler = NewiMessageHandler(br)
 	br.WebsocketHandler = NewWebsocketCommandHandler(br)
 	br.wsOnConnectWait.Add(1)
diff --git a/mark-read-mac.go b/mark-read-mac.go
new file mode 100644
index 0000000..64cf909
--- /dev/null
+++ b/mark-read-mac.go
@@ -0,0 +1,76 @@
+//go:build darwin && !ios
+
+package main
+
+import (
+	"context"
+	"database/sql"
+	"fmt"
+	"os"
+	"path/filepath"
+
+	"maunium.net/go/mautrix/appservice"
+	"maunium.net/go/mautrix/event"
+
+	"go.mau.fi/mautrix-imessage/imessage/mac/markread"
+)
+
+// initMarkRead: a conversation the owner reads on Matrix is opened in
+// Messages.app, which marks it read there and, through iCloud, on the
+// owner's other Apple devices (imessage/mac/markread). Upstream, the Mac
+// connector's SendReadReceipt does nothing, and only m.read reaches it:
+// this handler also takes m.read.private, which never tells the contact.
+func (br *IMBridge) initMarkRead() {
+	if br.Config.IMessage.Platform != "mac" || !br.Config.IMessage.MarkReadInMessages {
+		return
+	}
+	logger := br.Log.Sub("MarkRead")
+	home, err := os.UserHomeDir()
+	if err != nil {
+		logger.Warnln("Marquage lu dans Messages désactivé (dossier personnel introuvable):", err)
+		return
+	}
+	// Read-only: the marker only counts unread rows, it never writes chat.db.
+	db, err := sql.Open("sqlite3", fmt.Sprintf("file:%s?mode=ro", filepath.Join(home, "Library", "Messages", "chat.db")))
+	if err != nil {
+		logger.Warnln("Marquage lu dans Messages désactivé (chat.db):", err)
+		return
+	}
+	db.SetMaxOpenConns(1)
+	marker := markread.New(markread.System{}, markread.ChatDBUnread(db),
+		func(format string, args ...any) { logger.Infofln(format, args...) }, markread.DefaultTiming)
+	go marker.Run(context.Background())
+	br.EventProcessor.On(event.EphemeralEventReceipt, func(evt *event.Event) {
+		br.handleReceiptForMarkRead(marker, evt)
+	})
+	logger.Infoln("Marquage lu dans Messages activé (conversations à un seul correspondant)")
+}
+
+func (br *IMBridge) handleReceiptForMarkRead(marker *markread.Marker, evt *event.Event) {
+	if br.user == nil {
+		return
+	}
+	receipts := evt.Content.AsReceipt()
+	if receipts == nil {
+		return
+	}
+	for _, byType := range *receipts {
+		for _, receiptType := range []event.ReceiptType{event.ReceiptTypeRead, event.ReceiptTypeReadPrivate} {
+			receipt, ok := byType[receiptType][br.user.MXID]
+			if !ok {
+				continue
+			}
+			// The bridge's own echo of a read made in Messages (double
+			// puppet): already read on the Apple side.
+			if source, _ := receipt.Extra[appservice.DoublePuppetKey].(string); source != "" && source == br.Name {
+				continue
+			}
+			portal := br.GetPortalByMXID(evt.RoomID)
+			if portal == nil || portal.GUID == "" {
+				return
+			}
+			marker.Request(portal.GUID)
+			return
+		}
+	}
+}
diff --git a/mark-read-other.go b/mark-read-other.go
new file mode 100644
index 0000000..e12fd7e
--- /dev/null
+++ b/mark-read-other.go
@@ -0,0 +1,6 @@
+//go:build !darwin || ios
+
+package main
+
+// initMarkRead: marking read in Messages.app exists only on the Mac connector.
+func (br *IMBridge) initMarkRead() {}
