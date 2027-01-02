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
  revision 8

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
  #
  # Catch-up of what a stopped bridge missed (catchup.go): upstream's forward
  # backfill asks chat.db, per portal, for what is newer than the LAST
  # bridged message, so one live message after an outage hides the whole
  # hole (a bridge killed and restarted in a loop relays a message now and
  # then). At startup, every message of the last `catchup_hours` (168) whose
  # GUID is neither in the bridge database nor in the history importer's
  # state (`catchup_known_events_file`) goes, oldest first, through the live
  # handler, with its real time. Above `catchup_max_messages` (300) nothing
  # is sent; `catchup_dry_run` logs the counts only. Logs: counts and hashed
  # chat IDs, never a text, a number or an address.
  #
  # Edits and unsends made in Messages (imessage/mac/changes.go): Messages
  # rewrites the row in place (date_edited, date_retracted, attributedBody)
  # and the ROWID watcher never saw it. After each chat.db change, and at
  # startup from a checkpoint kept in the bridge database (kv_store
  # `fh_changes_checkpoint`), the rows edited or unsent since are handed to
  # the bridge: an edit becomes an m.replace of the text part, dated when it
  # was made; an unsend a redaction. Matrix -> iMessage edits stay
  # unsupported: Messages' AppleScript dictionary cannot edit or unsend.
  #
  # Attachments not downloaded yet (imessage/mac/pending_attachments.go):
  # with Messages in iCloud, a message sent from another device (the iPhone)
  # can reach chat.db before Messages on the Mac has downloaded its
  # attachment (filename still NULL, or the file not on disk yet). Upstream
  # reads the row once, fails with "open : no such file or directory" and
  # never tries again: the photo never reaches Matrix. Such a message is now
  # held back and relayed, re-read from chat.db, once every attachment is on
  # disk (whole, when `total_bytes` is known): rechecked after every chat.db
  # change and on a timer (2 s doubling to 1 min), relayed as it is after
  # 15 min. Live messages and the startup catch-up alike. Logs: message GUIDs
  # and delays only.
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
diff --git a/catchup.go b/catchup.go
new file mode 100644
index 0000000..961b2e3
--- /dev/null
+++ b/catchup.go
@@ -0,0 +1,290 @@
+// mautrix-imessage - A Matrix-iMessage puppeting bridge.
+// Copyright (C) 2026 FlowHub
+//
+// This program is free software: you can redistribute it and/or modify
+// it under the terms of the GNU Affero General Public License as published by
+// the Free Software Foundation, either version 3 of the License, or
+// (at your option) any later version.
+//
+// This program is distributed in the hope that it will be useful,
+// but WITHOUT ANY WARRANTY; without even the implied warranty of
+// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
+// GNU Affero General Public License for more details.
+//
+// You should have received a copy of the GNU Affero General Public License
+// along with this program.  If not, see <https://www.gnu.org/licenses/>.
+
+package main
+
+// Catch-up at startup of what a stopped bridge missed.
+//
+// The upstream forward backfill asks chat.db, per portal, for the messages
+// newer than the LAST bridged one. One live message after an outage moves that
+// mark past the whole hole: a bridge killed and restarted in a loop relays a
+// message now and then, and everything received in between is never bridged.
+//
+// Here the question is per MESSAGE: every message of the last catchup_hours
+// whose GUID the bridge never stored (nor the history importer) is handed,
+// oldest first, to the same handler as the live ones, which sends it with its
+// real time. The edits and unsends made in Messages since the saved
+// checkpoint are applied the same way. Logs carry counts and hashed chat IDs,
+// never a text, a number or an address.
+
+import (
+	"crypto/sha256"
+	"encoding/hex"
+	"encoding/json"
+	"os"
+	"strconv"
+	"sync"
+	"time"
+
+	"maunium.net/go/mautrix/event"
+
+	"go.mau.fi/mautrix-imessage/database"
+	"go.mau.fi/mautrix-imessage/imessage"
+)
+
+const kvChangesCheckpoint = "fh_changes_checkpoint"
+
+var changesCheckpointLock sync.Mutex
+
+func hashedChat(guid string) string {
+	sum := sha256.Sum256([]byte(guid))
+	return hex.EncodeToString(sum[:4])
+}
+
+// knownImportedGUIDs reads the history importer's state: the GUIDs it already
+// wrote to Matrix itself, which the bridge database does not know.
+func knownImportedGUIDs(path string) map[string]bool {
+	known := map[string]bool{}
+	if path == "" {
+		return known
+	}
+	data, err := os.ReadFile(path)
+	if err != nil {
+		return known
+	}
+	var state struct {
+		Events map[string]string `json:"evenements"`
+	}
+	if json.Unmarshal(data, &state) == nil {
+		for guid := range state.Events {
+			known[guid] = true
+		}
+	}
+	return known
+}
+
+type bridgedChecker interface {
+	isBridged(guid string) bool
+}
+
+type dbBridgedChecker struct{ db *database.Database }
+
+func (c dbBridgedChecker) isBridged(guid string) bool {
+	var one int
+	err := c.db.QueryRow("SELECT 1 FROM message WHERE guid=$1 UNION ALL SELECT 1 FROM tapback WHERE guid=$1 LIMIT 1", guid).Scan(&one)
+	return err == nil
+}
+
+func isEmptyMessage(msg *imessage.Message) bool {
+	return msg.Tapback == nil && len(msg.Text) == 0 && len(msg.Subject) == 0 && len(msg.Attachments) == 0
+}
+
+type catchupStat struct {
+	Count, FromMe, Tapbacks int
+	First, Last             time.Time
+}
+
+// selectMissed keeps, oldest first and once each, the messages that were never
+// bridged. Group actions and empty rows (unsent messages) are left alone.
+func selectMissed(msgs []*imessage.Message, checker bridgedChecker, known map[string]bool) ([]*imessage.Message, map[string]*catchupStat) {
+	seen := map[string]bool{}
+	stats := map[string]*catchupStat{}
+	var missed []*imessage.Message
+	for _, msg := range msgs {
+		if msg.ItemType != imessage.ItemTypeMessage || seen[msg.GUID] || known[msg.GUID] || isEmptyMessage(msg) {
+			continue
+		}
+		seen[msg.GUID] = true
+		if checker.isBridged(msg.GUID) {
+			continue
+		}
+		missed = append(missed, msg)
+		key := hashedChat(msg.ChatGUID)
+		st, ok := stats[key]
+		if !ok {
+			st = &catchupStat{First: msg.Time}
+			stats[key] = st
+		}
+		st.Count++
+		if msg.IsFromMe {
+			st.FromMe++
+		}
+		if msg.Tapback != nil {
+			st.Tapbacks++
+		}
+		st.Last = msg.Time
+	}
+	return missed, stats
+}
+
+func (br *IMBridge) changesCheckpoint(floor time.Time) time.Time {
+	if v := br.DB.KV.Get(kvChangesCheckpoint); v != "" {
+		if ms, err := strconv.ParseInt(v, 10, 64); err == nil && time.UnixMilli(ms).After(floor) {
+			return time.UnixMilli(ms)
+		}
+	}
+	return floor
+}
+
+// noteChange moves the saved checkpoint past an edit or unsend just applied.
+func (br *IMBridge) noteChange(at time.Time) {
+	if at.IsZero() {
+		return
+	}
+	changesCheckpointLock.Lock()
+	defer changesCheckpointLock.Unlock()
+	if v := br.DB.KV.Get(kvChangesCheckpoint); v != "" {
+		if ms, err := strconv.ParseInt(v, 10, 64); err == nil && ms >= at.UnixMilli() {
+			return
+		}
+	}
+	br.DB.KV.Set(kvChangesCheckpoint, strconv.FormatInt(at.UnixMilli(), 10))
+}
+
+func (br *IMBridge) CatchUp() {
+	cfg := br.Config.Bridge.Backfill
+	if cfg.CatchupHours <= 0 {
+		br.ZLog.Debug().Msg("Catch-up disabled (catchup_hours is 0)")
+		return
+	}
+	injector, ok := br.IM.(imessage.MessageInjector)
+	if !ok {
+		br.ZLog.Debug().Msg("Catch-up not supported by this connector")
+		return
+	}
+	floor := time.Now().Add(-time.Duration(cfg.CatchupHours) * time.Hour)
+	checker := dbBridgedChecker{br.DB}
+
+	// Edits and unsends first, on messages already bridged only: a message
+	// still missing is bridged below with its latest text.
+	if tracker, ok := br.IM.(imessage.ChangeTracker); ok {
+		since := br.changesCheckpoint(floor)
+		changed, err := tracker.ChangesSince(since)
+		if err != nil {
+			br.ZLog.Warn().Err(err).Msg("Catch-up: failed to read edits and unsends")
+		}
+		edits, unsends := 0, 0
+		for _, msg := range changed {
+			if !checker.isBridged(msg.GUID) {
+				continue
+			}
+			if msg.IsRetracted {
+				unsends++
+			} else {
+				edits++
+			}
+			if !cfg.CatchupDryRun {
+				injector.InjectMessage(msg)
+			}
+		}
+		br.ZLog.Info().Int("edits", edits).Int("unsends", unsends).Time("since", since).
+			Bool("dry_run", cfg.CatchupDryRun).Msg("Catch-up: edits and unsends made in Messages")
+	}
+
+	msgs, err := br.IM.GetMessagesSinceDate("", floor, "")
+	if err != nil {
+		br.ZLog.Error().Err(err).Msg("Catch-up: failed to read chat.db")
+		return
+	}
+	missed, stats := selectMissed(msgs, checker, knownImportedGUIDs(cfg.CatchupKnownEventsFile))
+	for chat, st := range stats {
+		br.ZLog.Info().Str("chat_hash", chat).Int("missed", st.Count).Int("from_me", st.FromMe).
+			Int("tapbacks", st.Tapbacks).Time("first", st.First).Time("last", st.Last).
+			Msg("Catch-up: missed messages in chat")
+	}
+	if len(missed) > cfg.CatchupMaxMessages && cfg.CatchupMaxMessages > 0 {
+		br.ZLog.Error().Int("missed", len(missed)).Int("max", cfg.CatchupMaxMessages).
+			Msg("Catch-up: too many missed messages, nothing sent (raise catchup_max_messages after checking)")
+		return
+	}
+	if cfg.CatchupDryRun {
+		br.ZLog.Info().Int("missed", len(missed)).Int("chats", len(stats)).Int("read", len(msgs)).
+			Msg("Catch-up (dry run): nothing sent")
+		return
+	}
+	for _, msg := range missed {
+		injector.InjectMessage(msg)
+	}
+	br.ZLog.Info().Int("missed", len(missed)).Int("chats", len(stats)).Int("read", len(msgs)).
+		Msg("Catch-up: missed messages handed to the bridge")
+}
+
+// handleiMessageEdit applies an edit made in Messages to the bridged message:
+// an m.replace of its text part, dated when the edit was made.
+func (portal *Portal) handleiMessageEdit(msg *imessage.Message) bool {
+	if len(msg.Text) == 0 {
+		portal.zlog.Warn().Str("message_guid", msg.GUID).Msg("Edited message has no readable text, edit not bridged")
+		return false
+	}
+	intent := portal.getIntentForMessage(msg, nil)
+	if intent == nil {
+		return false
+	}
+	parts := portal.convertiMessage(msg, intent)
+	textIndex := -1
+	for i, part := range parts {
+		if part.Type == event.EventMessage && part.Content != nil &&
+			(part.Content.MsgType == event.MsgText || part.Content.MsgType == event.MsgNotice || part.Content.MsgType == event.MsgEmote) {
+			textIndex = i
+		}
+	}
+	if textIndex < 0 {
+		portal.zlog.Warn().Str("message_guid", msg.GUID).Msg("Edited message has no text part, edit not bridged")
+		return false
+	}
+	target := portal.bridge.DB.Message.GetByGUID(portal.GUID, msg.GUID, textIndex)
+	if target == nil {
+		target = portal.bridge.DB.Message.GetLastByGUID(portal.GUID, msg.GUID)
+	}
+	if target == nil || target.MXID == "" {
+		return false
+	}
+	converted := parts[textIndex]
+	converted.Content.SetEdit(target.MXID)
+	ts := msg.ChangedAt.UnixMilli()
+	if msg.ChangedAt.IsZero() {
+		ts = 0
+	}
+	resp, err := portal.sendMessage(intent, converted.Type, converted.Content, converted.Extra, ts)
+	if err != nil {
+		portal.zlog.Error().Err(err).Str("message_guid", msg.GUID).Msg("Failed to bridge edit")
+		return false
+	}
+	portal.zlog.Debug().Str("message_guid", msg.GUID).Str("edit_event_id", resp.EventID.String()).
+		Str("target_event_id", target.MXID.String()).Msg("Bridged edit made in Messages")
+	return true
+}
+
+// handleiMessageChange is the part of HandleiMessage for a message edited or
+// unsent in Messages. It returns false when the message was never bridged, so
+// that an edited one is bridged as new (with its latest text).
+func (portal *Portal) handleiMessageChange(msg *imessage.Message, dbMessage *database.Message) (handled bool) {
+	defer func() {
+		if handled {
+			portal.bridge.noteChange(msg.ChangedAt)
+		}
+	}()
+	if dbMessage == nil || dbMessage.MXID == "" {
+		// An unsent message we never had: nothing to remove.
+		return msg.IsRetracted
+	}
+	if msg.IsRetracted {
+		portal.HandleMessageRevoke(*msg)
+		return true
+	}
+	portal.handleiMessageEdit(msg)
+	return true
+}
diff --git a/catchup_test.go b/catchup_test.go
new file mode 100644
index 0000000..5f50a13
--- /dev/null
+++ b/catchup_test.go
@@ -0,0 +1,82 @@
+package main
+
+import (
+	"os"
+	"path/filepath"
+	"testing"
+	"time"
+
+	"go.mau.fi/mautrix-imessage/imessage"
+)
+
+type fakeChecker map[string]bool
+
+func (f fakeChecker) isBridged(guid string) bool { return f[guid] }
+
+func msgAt(guid, chat string, t time.Time, text string) *imessage.Message {
+	return &imessage.Message{GUID: guid, ChatGUID: chat, Time: t, Text: text, ItemType: imessage.ItemTypeMessage}
+}
+
+func TestSelectMissedKeepsOnlyWhatWasNeverBridged(t *testing.T) {
+	base := time.Date(2026, 12, 28, 12, 0, 0, 0, time.UTC)
+	fromMe := msgAt("mine", "any;-;a", base.Add(4*time.Minute), "x")
+	fromMe.IsFromMe = true
+	tapback := msgAt("tap", "any;-;a", base.Add(5*time.Minute), "")
+	tapback.Tapback = &imessage.Tapback{TargetGUID: "bridged"}
+	group := msgAt("rename", "any;-;g", base.Add(6*time.Minute), "")
+	group.ItemType = imessage.ItemTypeName
+	msgs := []*imessage.Message{
+		msgAt("bridged", "any;-;a", base, "x"), // already in the bridge database
+		msgAt("hole-1", "any;-;a", base.Add(time.Minute), "x"),
+		msgAt("imported", "any;-;b", base.Add(2*time.Minute), "x"), // written by the importer
+		msgAt("unsent", "any;-;a", base.Add(3*time.Minute), ""),    // empty row
+		fromMe,
+		tapback,
+		group,
+		msgAt("hole-1", "any;-;a", base.Add(time.Minute), "x"), // same row twice (joined chats)
+		msgAt("hole-2", "any;-;b", base.Add(7*time.Minute), "x"),
+	}
+	missed, stats := selectMissed(msgs, fakeChecker{"bridged": true}, map[string]bool{"imported": true})
+	var guids []string
+	for _, m := range missed {
+		guids = append(guids, m.GUID)
+	}
+	want := []string{"hole-1", "mine", "tap", "hole-2"}
+	if len(guids) != len(want) {
+		t.Fatalf("missed = %v, want %v", guids, want)
+	}
+	for i := range want {
+		if guids[i] != want[i] {
+			t.Fatalf("missed = %v, want %v (oldest first)", guids, want)
+		}
+	}
+	a := stats[hashedChat("any;-;a")]
+	if a == nil || a.Count != 3 || a.FromMe != 1 || a.Tapbacks != 1 || !a.First.Equal(base.Add(time.Minute)) {
+		t.Errorf("stats of chat a: %+v", a)
+	}
+	if b := stats[hashedChat("any;-;b")]; b == nil || b.Count != 1 {
+		t.Errorf("stats of chat b: %+v", b)
+	}
+}
+
+func TestHashedChatHidesTheIdentifier(t *testing.T) {
+	h := hashedChat("any;-;+33600000000")
+	if len(h) != 8 || h == hashedChat("any;-;+33600000001") {
+		t.Errorf("hash %q", h)
+	}
+}
+
+func TestKnownImportedGUIDs(t *testing.T) {
+	dir := t.TempDir()
+	path := filepath.Join(dir, "import-etat.json")
+	if err := os.WriteFile(path, []byte(`{"execution": "1", "evenements": {"G1": "$e1", "G2": "$e2"}}`), 0o600); err != nil {
+		t.Fatal(err)
+	}
+	known := knownImportedGUIDs(path)
+	if !known["G1"] || !known["G2"] || len(known) != 2 {
+		t.Errorf("known = %v", known)
+	}
+	if len(knownImportedGUIDs(filepath.Join(dir, "absent.json"))) != 0 || len(knownImportedGUIDs("")) != 0 {
+		t.Error("a missing file must give no GUID")
+	}
+}
diff --git a/config/bridge.go b/config/bridge.go
index 18d5e92..456163b 100644
--- a/config/bridge.go
+++ b/config/bridge.go
@@ -57,7 +57,12 @@ type BridgeConfig struct {
 		InitialLimit         int     `yaml:"initial_limit"`
 		InitialSyncMaxAge    float64 `yaml:"initial_sync_max_age"`
 		UnreadHoursThreshold int     `yaml:"unread_hours_threshold"`
-		Immediate            struct {
+		// Catch-up of what a stopped bridge missed (FlowHub fork, catchup.go).
+		CatchupHours           int    `yaml:"catchup_hours"`
+		CatchupMaxMessages     int    `yaml:"catchup_max_messages"`
+		CatchupDryRun          bool   `yaml:"catchup_dry_run"`
+		CatchupKnownEventsFile string `yaml:"catchup_known_events_file"`
+		Immediate              struct {
 			MaxEvents int `yaml:"max_events"`
 		} `yaml:"immediate"`
 
diff --git a/config/upgrade.go b/config/upgrade.go
index 78da8d9..7303267 100644
--- a/config/upgrade.go
+++ b/config/upgrade.go
@@ -83,6 +83,10 @@ func DoUpgrade(helper *up.Helper) {
 	helper.Copy(up.Bool, "bridge", "backfill", "enable")
 	helper.Copy(up.Int, "bridge", "backfill", "unread_hours_threshold")
 	helper.Copy(up.Bool, "bridge", "backfill", "only_backfill")
+	helper.Copy(up.Int, "bridge", "backfill", "catchup_hours")
+	helper.Copy(up.Int, "bridge", "backfill", "catchup_max_messages")
+	helper.Copy(up.Bool, "bridge", "backfill", "catchup_dry_run")
+	helper.Copy(up.Str, "bridge", "backfill", "catchup_known_events_file")
 	helper.Copy(up.Int, "bridge", "backfill", "immediate", "max_events")
 	helper.Copy(up.List, "bridge", "backfill", "deferred")
 	helper.Copy(up.Bool, "bridge", "periodic_sync")
diff --git a/example-config.yaml b/example-config.yaml
index 58baf9e..bb211a5 100644
--- a/example-config.yaml
+++ b/example-config.yaml
@@ -163,6 +163,23 @@ bridge:
         # If a backfilled chat is older than this number of hours, mark it as read even if it's unread on iMessage.
         # Set to -1 to let any chat be unread.
         unread_hours_threshold: 720
+        # Catch-up at startup: every message of the last `catchup_hours` hours
+        # that is in chat.db but was never bridged (bridge stopped, relay cut,
+        # killed mid-way) is bridged now, oldest first, with its real time.
+        # A message counts as bridged when its GUID is in the bridge database
+        # (or in `catchup_known_events_file`, the history importer's state).
+        # Edits and unsends made in Messages since the last run are applied
+        # too (m.replace, redaction). 0 disables the catch-up.
+        catchup_hours: 168
+        # Above this many missed messages, nothing is sent and the bridge says
+        # so in its log: that looks like a broken database, not an outage.
+        catchup_max_messages: 300
+        # Log what the catch-up would send (counts only), send nothing.
+        catchup_dry_run: false
+        # JSON file whose "evenements" object maps message GUIDs already
+        # written to Matrix by the history importer. Relative to the working
+        # directory; a missing file is ignored.
+        catchup_known_events_file: import-etat.json
 
         #########################################################################
         # The settings below are only applicable if you are:                    #
diff --git a/imessage/interface.go b/imessage/interface.go
index 719002b..7385353 100644
--- a/imessage/interface.go
+++ b/imessage/interface.go
@@ -52,6 +52,20 @@ type VenturaFeatures interface {
 	EditMessage(chatID, targetGUID string, newText string, targetPart int) (*SendResponse, error)
 }
 
+// ChangeTracker is implemented by connectors that learn about edits and
+// unsends after the fact (mac: rows updated in place in chat.db).
+type ChangeTracker interface {
+	// ChangesSince returns the messages edited or unsent after since, oldest
+	// change first, flagged IsEdited or IsRetracted, with ChangedAt.
+	ChangesSince(since time.Time) ([]*Message, error)
+}
+
+// MessageInjector lets the bridge hand a message to the connector's own
+// message channel, so that it is handled in order with the live ones.
+type MessageInjector interface {
+	InjectMessage(msg *Message)
+}
+
 type API interface {
 	Start(readyCallback func()) error
 	Stop()
diff --git a/imessage/mac/changes.go b/imessage/mac/changes.go
new file mode 100644
index 0000000..ad9b036
--- /dev/null
+++ b/imessage/mac/changes.go
@@ -0,0 +1,213 @@
+// mautrix-imessage - A Matrix-iMessage puppeting bridge.
+// Copyright (C) 2026 FlowHub
+//
+// This program is free software: you can redistribute it and/or modify
+// it under the terms of the GNU Affero General Public License as published by
+// the Free Software Foundation, either version 3 of the License, or
+// (at your option) any later version.
+//
+// This program is distributed in the hope that it will be useful,
+// but WITHOUT ANY WARRANTY; without even the implied warranty of
+// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
+// GNU Affero General Public License for more details.
+//
+// You should have received a copy of the GNU Affero General Public License
+// along with this program.  If not, see <https://www.gnu.org/licenses/>.
+
+package mac
+
+// Edits and unsends made in Messages.
+//
+// Messages records an edit or an unsend IN PLACE: the row of the message keeps
+// its ROWID, gets date_edited (and date_retracted for an unsend) and a new
+// attributedBody. The watcher only reads rows past the last ROWID it saw, so
+// it never saw them: an edited message stayed with its first text on Matrix.
+//
+// changeTracker reads the rows whose date_edited or date_retracted moved past
+// a checkpoint, after every chat.db change and once at startup from the
+// bridge's saved checkpoint, and hands them to the bridge flagged IsEdited or
+// IsRetracted, with ChangedAt, through the same channel as new messages.
+
+import (
+	"database/sql"
+	"fmt"
+	"strings"
+	"sync"
+	"time"
+
+	"go.mau.fi/mautrix-imessage/imessage"
+)
+
+const changedRowsQuery = `
+SELECT message.guid, COALESCE(message.date_edited, 0), COALESCE(message.date_retracted, 0)
+FROM message
+WHERE message.date_edited > $1 OR COALESCE(message.date_retracted, 0) > $1
+ORDER BY MAX(COALESCE(message.date_edited, 0), COALESCE(message.date_retracted, 0)) ASC
+LIMIT 500
+`
+
+const attributedBodyQuery = `SELECT attributedBody FROM message WHERE guid = $1`
+
+type changeTracker struct {
+	lock  sync.Mutex
+	since int64 // Apple-epoch nanoseconds
+	rows  *sql.Stmt
+	body  *sql.Stmt
+}
+
+type changedRow struct {
+	GUID      string
+	Edited    int64
+	Retracted int64
+}
+
+func (c changedRow) changedAt() int64 {
+	if c.Retracted > c.Edited {
+		return c.Retracted
+	}
+	return c.Edited
+}
+
+func appleNanos(t time.Time) int64 {
+	return t.UnixNano() - imessage.AppleEpoch.UnixNano()
+}
+
+func fromAppleNanos(ns int64) time.Time {
+	return time.Unix(imessage.AppleEpoch.Unix(), ns)
+}
+
+// prepareChanges is best effort: an old macOS without date_edited simply has
+// no edits to follow.
+func (mac *macOSDatabase) prepareChanges() {
+	if !columnExists(mac.chatDB, "message", "date_edited") {
+		mac.log.Infoln("chat.db has no date_edited column: edits and unsends are not followed")
+		return
+	}
+	query := changedRowsQuery
+	if !columnExists(mac.chatDB, "message", "date_retracted") {
+		query = strings.ReplaceAll(query, "COALESCE(message.date_retracted, 0)", "0")
+	}
+	rows, err := mac.chatDB.Prepare(query)
+	if err != nil {
+		mac.log.Warnln("Failed to prepare changed messages query:", err)
+		return
+	}
+	body, err := mac.chatDB.Prepare(attributedBodyQuery)
+	if err != nil {
+		mac.log.Warnln("Failed to prepare attributedBody query:", err)
+		return
+	}
+	mac.changes = &changeTracker{rows: rows, body: body, since: appleNanos(time.Now())}
+}
+
+func (c *changeTracker) changedSince(since int64) ([]changedRow, error) {
+	res, err := c.rows.Query(since)
+	if err != nil {
+		return nil, fmt.Errorf("error querying changed messages: %w", err)
+	}
+	defer res.Close()
+	var out []changedRow
+	for res.Next() {
+		var row changedRow
+		if err = res.Scan(&row.GUID, &row.Edited, &row.Retracted); err != nil {
+			return out, fmt.Errorf("error scanning changed message: %w", err)
+		}
+		out = append(out, row)
+	}
+	return out, res.Err()
+}
+
+// latestText is the text after the edit: Messages rewrites attributedBody,
+// the text column may still hold the first version.
+func (mac *macOSDatabase) latestText(guid string) string {
+	var blob []byte
+	if err := mac.changes.body.QueryRow(guid).Scan(&blob); err != nil || len(blob) == 0 {
+		return ""
+	}
+	decoded, err := meowDecodeAttributedString(blob)
+	if err != nil {
+		mac.log.Warnfln("Failed to decode attributedBody of edited %s: %v", guid, err)
+		return ""
+	}
+	return strings.TrimSpace(decoded.Content)
+}
+
+// changedMessages reads the messages edited or unsent after since and moves
+// the checkpoint past them.
+func (mac *macOSDatabase) changedMessages(since int64) ([]*imessage.Message, error) {
+	rows, err := mac.changes.changedSince(since)
+	if err != nil {
+		return nil, err
+	}
+	messages := make([]*imessage.Message, 0, len(rows))
+	for _, row := range rows {
+		res, err := mac.singleMessageQuery.Query(row.GUID)
+		if err != nil {
+			return messages, fmt.Errorf("error querying changed message: %w", err)
+		}
+		scanned, err := mac.scanMessages(res)
+		res.Close()
+		if err != nil {
+			return messages, err
+		}
+		if len(scanned) == 0 {
+			continue
+		}
+		msg := scanned[0]
+		msg.ChangedAt = fromAppleNanos(row.changedAt())
+		if row.Retracted > 0 {
+			msg.IsRetracted = true
+		} else {
+			msg.IsEdited = true
+			if text := mac.latestText(row.GUID); text != "" {
+				msg.Text = text
+			}
+		}
+		messages = append(messages, msg)
+	}
+	mac.changes.lock.Lock()
+	for _, row := range rows {
+		if row.changedAt() > mac.changes.since {
+			mac.changes.since = row.changedAt()
+		}
+	}
+	mac.changes.lock.Unlock()
+	return messages, nil
+}
+
+func (mac *macOSDatabase) pollChanges() []*imessage.Message {
+	if mac.changes == nil {
+		return nil
+	}
+	mac.changes.lock.Lock()
+	since := mac.changes.since
+	mac.changes.lock.Unlock()
+	messages, err := mac.changedMessages(since)
+	if err != nil {
+		mac.log.Warnln("Error reading edited/unsent messages after fsevent:", err)
+	}
+	return messages
+}
+
+// ChangesSince implements imessage.ChangeTracker: the messages edited or
+// unsent after since (the bridge's checkpoint), oldest change first. The
+// watcher goes on from the latest of them.
+func (mac *macOSDatabase) ChangesSince(since time.Time) ([]*imessage.Message, error) {
+	if mac.changes == nil {
+		return nil, nil
+	}
+	mac.changes.lock.Lock()
+	if ns := appleNanos(since); ns < mac.changes.since {
+		mac.changes.since = ns
+	}
+	start := mac.changes.since
+	mac.changes.lock.Unlock()
+	return mac.changedMessages(start)
+}
+
+// InjectMessage implements imessage.MessageInjector: the bridge's startup
+// catch-up goes through the same channel, and the same single consumer, as
+// the messages the watcher reads.
+func (mac *macOSDatabase) InjectMessage(msg *imessage.Message) {
+	mac.Messages <- msg
+}
diff --git a/imessage/mac/changes_test.go b/imessage/mac/changes_test.go
new file mode 100644
index 0000000..d3c3287
--- /dev/null
+++ b/imessage/mac/changes_test.go
@@ -0,0 +1,149 @@
+package mac
+
+import (
+	"database/sql"
+	"path/filepath"
+	"strings"
+	"testing"
+	"time"
+
+	log "maunium.net/go/maulogger/v2"
+
+	"go.mau.fi/mautrix-imessage/imessage"
+)
+
+// A chat.db with just what the queries read.
+const fakeChatDB = `
+CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
+CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, group_id TEXT);
+CREATE TABLE message (
+  ROWID INTEGER PRIMARY KEY, guid TEXT, date INTEGER, subject TEXT, text TEXT, attributedBody BLOB,
+  handle_id INTEGER, other_handle INTEGER, is_from_me INTEGER DEFAULT 0, date_read INTEGER DEFAULT 0,
+  is_delivered INTEGER DEFAULT 1, is_sent INTEGER DEFAULT 1, is_emote INTEGER DEFAULT 0, is_audio_message INTEGER DEFAULT 0,
+  thread_originator_guid TEXT, thread_originator_part TEXT, associated_message_guid TEXT, associated_message_type INTEGER DEFAULT 0,
+  group_title TEXT, item_type INTEGER DEFAULT 0, group_action_type INTEGER DEFAULT 0,
+  date_edited INTEGER DEFAULT 0 %s
+);
+CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
+CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT, mime_type TEXT, transfer_name TEXT);
+CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
+INSERT INTO handle VALUES (1, 'contact-a', 'iMessage');
+INSERT INTO chat VALUES (1, 'any;-;contact-a', '');
+`
+
+func fakeMac(t *testing.T, withRetracted bool) *macOSDatabase {
+	t.Helper()
+	db, err := sql.Open("sqlite3", "file:"+filepath.Join(t.TempDir(), "chat.db"))
+	if err != nil {
+		t.Fatal(err)
+	}
+	extra := ""
+	if withRetracted {
+		extra = ", date_retracted INTEGER DEFAULT 0"
+	}
+	if _, err = db.Exec(strings.Replace(fakeChatDB, "%s", extra, 1)); err != nil {
+		t.Fatal(err)
+	}
+	mac := &macOSDatabase{log: log.Create(), chatDB: db}
+	if mac.singleMessageQuery, err = db.Prepare(singleMessageQuery); err != nil {
+		t.Fatal(err)
+	}
+	if mac.attachmentsQuery, err = db.Prepare(attachmentsQuery); err != nil {
+		t.Fatal(err)
+	}
+	mac.prepareChanges()
+	if mac.changes == nil {
+		t.Fatal("changes not prepared")
+	}
+	return mac
+}
+
+func at(t time.Time) int64 { return appleNanos(t) }
+
+func addMessage(t *testing.T, mac *macOSDatabase, rowID int, guid, text string, sent, edited, retracted time.Time) {
+	t.Helper()
+	cols := "ROWID, guid, date, text, handle_id, date_edited"
+	vals := []any{rowID, guid, at(sent), text, 1, int64(0)}
+	if !edited.IsZero() {
+		vals[5] = at(edited)
+	}
+	if !retracted.IsZero() {
+		cols += ", date_retracted"
+		vals = append(vals, at(retracted))
+	}
+	q := "INSERT INTO message (" + cols + ") VALUES (?" + strings.Repeat(", ?", len(vals)-1) + ")"
+	if _, err := mac.chatDB.Exec(q, vals...); err != nil {
+		t.Fatal(err)
+	}
+	if _, err := mac.chatDB.Exec("INSERT INTO chat_message_join VALUES (1, ?)", rowID); err != nil {
+		t.Fatal(err)
+	}
+}
+
+func TestChangesSinceFlagsEditsAndUnsends(t *testing.T) {
+	mac := fakeMac(t, true)
+	base := time.Now().Add(-2 * time.Hour).Truncate(time.Second)
+	addMessage(t, mac, 1, "plain", "a", base, time.Time{}, time.Time{})
+	addMessage(t, mac, 2, "edited", "b2", base.Add(time.Minute), base.Add(3*time.Minute), time.Time{})
+	addMessage(t, mac, 3, "unsent", "", base.Add(2*time.Minute), base.Add(4*time.Minute), base.Add(4*time.Minute))
+	addMessage(t, mac, 4, "old-edit", "c", base.Add(-time.Hour), base.Add(-50*time.Minute), time.Time{})
+
+	got, err := mac.ChangesSince(base)
+	if err != nil {
+		t.Fatal(err)
+	}
+	if len(got) != 2 {
+		t.Fatalf("want 2 changed messages, got %d", len(got))
+	}
+	if got[0].GUID != "edited" || !got[0].IsEdited || got[0].IsRetracted || got[0].Text != "b2" {
+		t.Errorf("first change: %+v", got[0])
+	}
+	if !got[0].ChangedAt.Equal(base.Add(3 * time.Minute)) {
+		t.Errorf("edit time: %v", got[0].ChangedAt)
+	}
+	if got[1].GUID != "unsent" || !got[1].IsRetracted {
+		t.Errorf("second change: %+v", got[1])
+	}
+
+	// The checkpoint moved past them: nothing new on the next poll.
+	if again := mac.pollChanges(); len(again) != 0 {
+		t.Errorf("poll after catch-up returned %d messages", len(again))
+	}
+	// A later edit is seen once.
+	if _, err = mac.chatDB.Exec("UPDATE message SET date_edited=?, text='a2' WHERE guid='plain'", at(base.Add(10*time.Minute))); err != nil {
+		t.Fatal(err)
+	}
+	next := mac.pollChanges()
+	if len(next) != 1 || next[0].GUID != "plain" || next[0].Text != "a2" || !next[0].IsEdited {
+		t.Fatalf("poll after a new edit: %+v", next)
+	}
+	if again := mac.pollChanges(); len(again) != 0 {
+		t.Errorf("edit seen twice")
+	}
+}
+
+func TestChangesWithoutDateRetracted(t *testing.T) {
+	mac := fakeMac(t, false)
+	base := time.Now().Add(-time.Hour).Truncate(time.Second)
+	addMessage(t, mac, 1, "edited", "x", base, base.Add(time.Minute), time.Time{})
+	got, err := mac.ChangesSince(base)
+	if err != nil {
+		t.Fatal(err)
+	}
+	if len(got) != 1 || !got[0].IsEdited {
+		t.Fatalf("got %+v", got)
+	}
+}
+
+func TestChangesSinceNeverMovesTheCheckpointForward(t *testing.T) {
+	mac := fakeMac(t, true)
+	now := time.Now()
+	mac.changes.since = at(now.Add(-time.Hour))
+	if _, err := mac.ChangesSince(now); err != nil {
+		t.Fatal(err)
+	}
+	if mac.changes.since != at(now.Add(-time.Hour)) {
+		t.Errorf("checkpoint moved forward without a change")
+	}
+	var _ = imessage.AppleEpoch
+}
diff --git a/imessage/mac/database.go b/imessage/mac/database.go
index 1a68220..a2cfb9a 100644
--- a/imessage/mac/database.go
+++ b/imessage/mac/database.go
@@ -51,6 +51,7 @@ type macOSDatabase struct {
 	Messages                     chan *imessage.Message
 	ReadReceipts                 chan *imessage.ReadReceipt
 	stopWakeupDetecting          chan struct{}
+	changes                      *changeTracker
 	stopWatching                 chan struct{}
 	stopWait                     sync.WaitGroup
 
diff --git a/imessage/mac/messages.go b/imessage/mac/messages.go
index d14cce1..316b2ae 100644
--- a/imessage/mac/messages.go
+++ b/imessage/mac/messages.go
@@ -229,6 +229,8 @@ func (mac *macOSDatabase) prepareMessages() error {
 		return fmt.Errorf("failed to prepare recent chats query: %w", err)
 	}
 
+	mac.prepareChanges()
+
 	mac.Messages = make(chan *imessage.Message)
 	mac.ReadReceipts = make(chan *imessage.ReadReceipt)
 	return nil
@@ -585,6 +587,9 @@ Loop:
 
 					mac.Messages <- message
 				}
+				for _, message := range mac.pollChanges() {
+					mac.Messages <- message
+				}
 				var newReceipts []*imessage.ReadReceipt
 				newReceipts, minReceiptTime, err = mac.getReadReceiptsSince(minReceiptTime)
 				if err != nil {
diff --git a/imessage/struct.go b/imessage/struct.go
index a26b0e4..9d0bf03 100644
--- a/imessage/struct.go
+++ b/imessage/struct.go
@@ -54,6 +54,8 @@ type Message struct {
 	IsAudioMessage bool `json:"is_audio_message"`
 	IsEdited       bool
 	IsRetracted    bool
+	// When the message was last edited or unsent in Messages (mac connector).
+	ChangedAt time.Time `json:"-"`
 
 	ReplyToGUID string   `json:"thread_originator_guid,omitempty"`
 	ReplyToPart int      `json:"thread_originator_part,omitempty"`
diff --git a/main.go b/main.go
index e48a2be..861453e 100644
--- a/main.go
+++ b/main.go
@@ -607,6 +607,7 @@ func (br *IMBridge) StartupSync() {
 			portal.Sync(true)
 		}
 	}
+	br.CatchUp()
 	br.ZLog.Info().Msg("Startup sync complete")
 	br.IM.PostStartupSyncHook()
 }
diff --git a/portal.go b/portal.go
index 071e9fc..1302524 100644
--- a/portal.go
+++ b/portal.go
@@ -2134,6 +2134,12 @@ func (portal *Portal) HandleiMessage(msg *imessage.Message) id.EventID {
 		portal.Update(nil)
 	}
 
+	// Edits and unsends made in Messages (catchup.go)
+	if (msg.IsEdited || msg.IsRetracted) && msg.Tapback == nil && portal.handleiMessageChange(msg, dbMessage) {
+		overrideSuccess = true
+		return ""
+	}
+
 	// Handle message tapbacks
 	if msg.Tapback != nil {
 		portal.HandleiMessageTapback(msg)
diff --git a/imessage/mac/changes.go b/imessage/mac/changes.go
index ad9b036..eea71ee 100644
--- a/imessage/mac/changes.go
+++ b/imessage/mac/changes.go
@@ -209,5 +209,8 @@ func (mac *macOSDatabase) ChangesSince(since time.Time) ([]*imessage.Message, er
 // catch-up goes through the same channel, and the same single consumer, as
 // the messages the watcher reads.
 func (mac *macOSDatabase) InjectMessage(msg *imessage.Message) {
+	if mac.holdForAttachments(msg) {
+		return
+	}
 	mac.Messages <- msg
 }
diff --git a/imessage/mac/database.go b/imessage/mac/database.go
index a2cfb9a..61f5edd 100644
--- a/imessage/mac/database.go
+++ b/imessage/mac/database.go
@@ -52,6 +52,7 @@ type macOSDatabase struct {
 	ReadReceipts                 chan *imessage.ReadReceipt
 	stopWakeupDetecting          chan struct{}
 	changes                      *changeTracker
+	attachmentWait               *attachmentWaiter
 	stopWatching                 chan struct{}
 	stopWait                     sync.WaitGroup
 
diff --git a/imessage/mac/messages.go b/imessage/mac/messages.go
index 316b2ae..dfc1841 100644
--- a/imessage/mac/messages.go
+++ b/imessage/mac/messages.go
@@ -230,6 +230,7 @@ func (mac *macOSDatabase) prepareMessages() error {
 	}
 
 	mac.prepareChanges()
+	mac.prepareAttachmentWaiter()
 
 	mac.Messages = make(chan *imessage.Message)
 	mac.ReadReceipts = make(chan *imessage.ReadReceipt)
@@ -554,6 +555,9 @@ func (mac *macOSDatabase) Start(readyCallback func()) error {
 	}
 	readyCallback()
 	lastRowID := int(lastRowIDSQL.Int32)
+	// Messages waiting for Messages to download an attachment (pending_attachments.go).
+	attachmentTicker := time.NewTicker(pendingAttachmentTick)
+	defer attachmentTicker.Stop()
 Loop:
 	for {
 		select {
@@ -585,11 +589,17 @@ Loop:
 						continue
 					}
 
+					if mac.holdForAttachments(message) {
+						continue
+					}
 					mac.Messages <- message
 				}
 				for _, message := range mac.pollChanges() {
 					mac.Messages <- message
 				}
+				for _, message := range mac.releaseAttachments(true) {
+					mac.Messages <- message
+				}
 				var newReceipts []*imessage.ReadReceipt
 				newReceipts, minReceiptTime, err = mac.getReadReceiptsSince(minReceiptTime)
 				if err != nil {
@@ -599,6 +609,14 @@ Loop:
 					mac.ReadReceipts <- receipt
 				}
 			}()
+		case <-attachmentTicker.C:
+			go func() {
+				handleLock.Lock()
+				defer handleLock.Unlock()
+				for _, message := range mac.releaseAttachments(false) {
+					mac.Messages <- message
+				}
+			}()
 		case err := <-watcher.Errors:
 			return fmt.Errorf("error in watcher: %w", err)
 		case <-stop:
diff --git a/imessage/mac/pending_attachments.go b/imessage/mac/pending_attachments.go
new file mode 100644
index 0000000..92207ce
--- /dev/null
+++ b/imessage/mac/pending_attachments.go
@@ -0,0 +1,203 @@
+// mautrix-imessage - A Matrix-iMessage puppeting bridge.
+// Copyright (C) 2027 FlowHub
+//
+// This program is free software: you can redistribute it and/or modify
+// it under the terms of the GNU Affero General Public License as published by
+// the Free Software Foundation, either version 3 of the License, or
+// (at your option) any later version.
+//
+// This program is distributed in the hope that it will be useful,
+// but WITHOUT ANY WARRANTY; without even the implied warranty of
+// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
+// GNU Affero General Public License for more details.
+//
+// You should have received a copy of the GNU Affero General Public License
+// along with this program.  If not, see <https://www.gnu.org/licenses/>.
+
+package mac
+
+// Attachments not downloaded yet.
+//
+// With Messages in iCloud, a message sent from another device (the iPhone)
+// can reach chat.db before Messages on the Mac has downloaded its
+// attachment: the attachment row is there, but its filename is still NULL,
+// or the file is not (fully) on disk yet. The watcher read the row once, the
+// bridge failed with "open : no such file or directory", and nothing ever
+// tried again: the photo never reached Matrix.
+//
+// attachmentWaiter holds such a message back. It is handed to the bridge,
+// re-read from chat.db, as soon as every attachment is on disk, or after
+// pendingAttachmentMaxWait as it is (the text is not lost, and the bridge
+// reports the missing media as before). It is rechecked after every chat.db
+// change (the download rewrites the attachment row) and on a timer, with a
+// delay that doubles up to pendingAttachmentMaxDelay.
+
+import (
+	"database/sql"
+	"os"
+	"path/filepath"
+	"sort"
+	"strings"
+	"sync"
+	"time"
+
+	"go.mau.fi/mautrix-imessage/imessage"
+)
+
+const (
+	pendingAttachmentFirstDelay = 2 * time.Second
+	pendingAttachmentMaxDelay   = time.Minute
+	pendingAttachmentMaxWait    = 15 * time.Minute
+	// How often the watcher looks at the waiting messages whose delay is up.
+	pendingAttachmentTick = time.Second
+)
+
+const attachmentTotalBytesQuery = `SELECT COALESCE(total_bytes, 0) FROM attachment WHERE guid = $1`
+
+type pendingMessage struct {
+	msg   *imessage.Message
+	since time.Time
+	next  time.Time
+	delay time.Duration
+}
+
+type attachmentWaiter struct {
+	lock       sync.Mutex
+	pending    map[string]*pendingMessage // message GUID
+	totalBytes *sql.Stmt                  // nil: chat.db has no total_bytes, size not checked
+	now        func() time.Time
+}
+
+func (mac *macOSDatabase) prepareAttachmentWaiter() {
+	w := &attachmentWaiter{pending: make(map[string]*pendingMessage), now: time.Now}
+	if columnExists(mac.chatDB, "attachment", "total_bytes") {
+		stmt, err := mac.chatDB.Prepare(attachmentTotalBytesQuery)
+		if err != nil {
+			mac.log.Warnln("Failed to prepare attachment size query, partial downloads won't be detected:", err)
+		} else {
+			w.totalBytes = stmt
+		}
+	}
+	mac.attachmentWait = w
+}
+
+func expandHome(path string) string {
+	if strings.HasPrefix(path, "~/") {
+		if home, err := os.UserHomeDir(); err == nil {
+			return filepath.Join(home, path[2:])
+		}
+	}
+	return path
+}
+
+// attachmentsReady says whether every attachment the bridge will read is
+// on disk, whole when chat.db knows its size.
+func (w *attachmentWaiter) attachmentsReady(msg *imessage.Message) bool {
+	for _, attachment := range msg.Attachments {
+		if attachment == nil {
+			continue
+		}
+		if attachment.PathOnDisk == "" {
+			return false
+		}
+		info, err := os.Stat(expandHome(attachment.PathOnDisk))
+		if err != nil || info.IsDir() {
+			return false
+		}
+		if w.totalBytes != nil && attachment.GUID != "" {
+			var total int64
+			if err = w.totalBytes.QueryRow(attachment.GUID).Scan(&total); err == nil && total > 0 && info.Size() < total {
+				return false
+			}
+		}
+	}
+	return true
+}
+
+// holdForAttachments keeps msg back and returns true if one of its
+// attachments is not on disk yet. Messages without attachments, tapbacks,
+// edits and unsends are never held.
+func (mac *macOSDatabase) holdForAttachments(msg *imessage.Message) bool {
+	w := mac.attachmentWait
+	if w == nil || len(msg.Attachments) == 0 || msg.Tapback != nil || msg.IsEdited || msg.IsRetracted {
+		return false
+	}
+	w.lock.Lock()
+	defer w.lock.Unlock()
+	if _, waiting := w.pending[msg.GUID]; waiting {
+		// Seen again (catch-up, ROWID watcher): still one message.
+		return true
+	}
+	if w.attachmentsReady(msg) {
+		return false
+	}
+	now := w.now()
+	w.pending[msg.GUID] = &pendingMessage{msg: msg, since: now, next: now.Add(pendingAttachmentFirstDelay), delay: pendingAttachmentFirstDelay}
+	mac.log.Infofln("Attachment of %s not downloaded by Messages yet, holding the message until it is (%d waiting)", msg.GUID, len(w.pending))
+	return true
+}
+
+// reread reads the message again from chat.db, for the attachment paths
+// Messages filled in since.
+func (mac *macOSDatabase) reread(guid string) *imessage.Message {
+	res, err := mac.singleMessageQuery.Query(guid)
+	if err != nil {
+		mac.log.Warnfln("Error re-reading %s for its attachments: %v", guid, err)
+		return nil
+	}
+	defer res.Close()
+	scanned, err := mac.scanMessages(res)
+	if err != nil || len(scanned) == 0 {
+		if err != nil {
+			mac.log.Warnfln("Error re-reading %s for its attachments: %v", guid, err)
+		}
+		return nil
+	}
+	return scanned[0]
+}
+
+// releaseAttachments returns the held messages that can go now: every
+// attachment on disk, or waited too long. all rechecks every waiting message
+// (chat.db changed), otherwise only those whose delay is up.
+func (mac *macOSDatabase) releaseAttachments(all bool) []*imessage.Message {
+	w := mac.attachmentWait
+	if w == nil {
+		return nil
+	}
+	w.lock.Lock()
+	defer w.lock.Unlock()
+	if len(w.pending) == 0 {
+		return nil
+	}
+	now := w.now()
+	var out []*imessage.Message
+	for guid, p := range w.pending {
+		if !all && now.Before(p.next) {
+			continue
+		}
+		msg := p.msg
+		if fresh := mac.reread(guid); fresh != nil {
+			msg = fresh
+			p.msg = fresh
+		}
+		switch {
+		case w.attachmentsReady(msg):
+			mac.log.Infofln("Attachment of %s downloaded after %s, relaying the message", guid, now.Sub(p.since).Round(time.Second))
+		case now.Sub(p.since) >= pendingAttachmentMaxWait:
+			mac.log.Warnfln("Attachment of %s still not downloaded after %s, relaying the message without it", guid, now.Sub(p.since).Round(time.Second))
+		default:
+			if !all {
+				p.delay *= 2
+				if p.delay > pendingAttachmentMaxDelay {
+					p.delay = pendingAttachmentMaxDelay
+				}
+				p.next = now.Add(p.delay)
+			}
+			continue
+		}
+		delete(w.pending, guid)
+		out = append(out, msg)
+	}
+	sort.SliceStable(out, func(i, j int) bool { return out[i].Time.Before(out[j].Time) })
+	return out
+}
diff --git a/imessage/mac/pending_attachments_test.go b/imessage/mac/pending_attachments_test.go
new file mode 100644
index 0000000..f52c37d
--- /dev/null
+++ b/imessage/mac/pending_attachments_test.go
@@ -0,0 +1,144 @@
+package mac
+
+import (
+	"os"
+	"path/filepath"
+	"testing"
+	"time"
+)
+
+// fakeMacWithAttachments is fakeMac with the attachment columns the waiter
+// reads, a fake clock, and message "photo" (ROWID 1) carrying attachment
+// "att" whose filename is still NULL, as Messages leaves it before the
+// download.
+func fakeMacWithAttachments(t *testing.T) (*macOSDatabase, *time.Time) {
+	t.Helper()
+	mac := fakeMac(t, true)
+	if _, err := mac.chatDB.Exec("ALTER TABLE attachment ADD COLUMN total_bytes INTEGER DEFAULT 0"); err != nil {
+		t.Fatal(err)
+	}
+	mac.prepareAttachmentWaiter()
+	now := time.Date(2027, 1, 2, 10, 6, 0, 0, time.UTC)
+	mac.attachmentWait.now = func() time.Time { return now }
+	addMessage(t, mac, 1, "photo", "", now, time.Time{}, time.Time{})
+	if _, err := mac.chatDB.Exec("INSERT INTO attachment (ROWID, guid, filename, mime_type, transfer_name, total_bytes) VALUES (1, 'att', NULL, 'image/heic', 'IMG.HEIC', 4)"); err != nil {
+		t.Fatal(err)
+	}
+	if _, err := mac.chatDB.Exec("INSERT INTO message_attachment_join VALUES (1, 1)"); err != nil {
+		t.Fatal(err)
+	}
+	return mac, &now
+}
+
+func setAttachmentFile(t *testing.T, mac *macOSDatabase, content string) string {
+	t.Helper()
+	path := filepath.Join(t.TempDir(), "IMG.HEIC")
+	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
+		t.Fatal(err)
+	}
+	if _, err := mac.chatDB.Exec("UPDATE attachment SET filename = ? WHERE guid = 'att'", path); err != nil {
+		t.Fatal(err)
+	}
+	return path
+}
+
+func TestAttachmentHeldUntilDownloaded(t *testing.T) {
+	mac, now := fakeMacWithAttachments(t)
+	msg := mac.reread("photo")
+	if msg == nil || len(msg.Attachments) != 1 || msg.Attachments[0].PathOnDisk != "" {
+		t.Fatalf("fixture: %+v", msg)
+	}
+	if !mac.holdForAttachments(msg) {
+		t.Fatal("message with an attachment not downloaded yet was not held")
+	}
+	if !mac.holdForAttachments(msg) {
+		t.Fatal("message seen again (catch-up) was not kept with the first")
+	}
+	if out := mac.releaseAttachments(true); len(out) != 0 {
+		t.Fatalf("released before the download: %d", len(out))
+	}
+
+	// Filename set, file only partly written: still waiting.
+	path := setAttachmentFile(t, mac, "ab")
+	*now = now.Add(3 * time.Second)
+	if out := mac.releaseAttachments(false); len(out) != 0 {
+		t.Fatal("released with a partial file")
+	}
+
+	// Whole file: released once, re-read with its path.
+	if err := os.WriteFile(path, []byte("abcd"), 0o600); err != nil {
+		t.Fatal(err)
+	}
+	out := mac.releaseAttachments(true)
+	if len(out) != 1 || out[0].GUID != "photo" || out[0].Attachments[0].PathOnDisk != path {
+		t.Fatalf("after the download: %+v", out)
+	}
+	if _, err := out[0].Attachments[0].Read(); err != nil {
+		t.Fatalf("released attachment unreadable: %v", err)
+	}
+	if again := mac.releaseAttachments(true); len(again) != 0 {
+		t.Error("released twice")
+	}
+}
+
+func TestAttachmentBackoffAndGiveUp(t *testing.T) {
+	mac, now := fakeMacWithAttachments(t)
+	if !mac.holdForAttachments(mac.reread("photo")) {
+		t.Fatal("not held")
+	}
+	p := mac.attachmentWait.pending["photo"]
+	*now = now.Add(time.Second)
+	mac.releaseAttachments(false)
+	if p.delay != pendingAttachmentFirstDelay {
+		t.Fatalf("checked before its delay: delay %s", p.delay)
+	}
+	for i := 0; i < 10; i++ {
+		*now = p.next
+		mac.releaseAttachments(false)
+	}
+	if p.delay != pendingAttachmentMaxDelay {
+		t.Fatalf("delay %s, want it capped at %s", p.delay, pendingAttachmentMaxDelay)
+	}
+	*now = p.since.Add(pendingAttachmentMaxWait)
+	out := mac.releaseAttachments(false)
+	if len(out) != 1 || out[0].GUID != "photo" {
+		t.Fatalf("not released after the maximum wait: %+v", out)
+	}
+	if len(mac.attachmentWait.pending) != 0 {
+		t.Error("still pending after giving up")
+	}
+}
+
+func TestReadyAttachmentsNotHeld(t *testing.T) {
+	mac, _ := fakeMacWithAttachments(t)
+	setAttachmentFile(t, mac, "abcd")
+	if mac.holdForAttachments(mac.reread("photo")) {
+		t.Error("message whose attachment is on disk was held")
+	}
+	addMessage(t, mac, 2, "text-only", "hello", time.Now(), time.Time{}, time.Time{})
+	if mac.holdForAttachments(mac.reread("text-only")) {
+		t.Error("message without attachment was held")
+	}
+}
+
+func TestNoTotalBytesColumn(t *testing.T) {
+	mac := fakeMac(t, true)
+	mac.prepareAttachmentWaiter()
+	if mac.attachmentWait.totalBytes != nil {
+		t.Fatal("size query prepared without total_bytes")
+	}
+	addMessage(t, mac, 1, "photo", "", time.Now(), time.Time{}, time.Time{})
+	path := filepath.Join(t.TempDir(), "IMG.HEIC")
+	if err := os.WriteFile(path, []byte("x"), 0o600); err != nil {
+		t.Fatal(err)
+	}
+	if _, err := mac.chatDB.Exec("INSERT INTO attachment VALUES (1, 'att', ?, 'image/heic', 'IMG.HEIC')", path); err != nil {
+		t.Fatal(err)
+	}
+	if _, err := mac.chatDB.Exec("INSERT INTO message_attachment_join VALUES (1, 1)"); err != nil {
+		t.Fatal(err)
+	}
+	if mac.holdForAttachments(mac.reread("photo")) {
+		t.Error("held although the file is on disk")
+	}
+}
