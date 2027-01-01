// Plain C interface over libtorrent.
//
// Rules:
//  - No C++ type or exception crosses this boundary.
//  - Pointers passed to callbacks are valid only until the callback returns.
//  - Calls on one tb_session must be serialized by the caller. The exception is
//    the notify callback, which libtorrent invokes on its own thread.
#ifndef TORRENT_BRIDGE_H
#define TORRENT_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct tb_session tb_session;

/// Caller-chosen torrent identity (a UUID). Info-hashes are unsuitable: a hybrid
/// torrent's preferred hash can change once a magnet link's metadata arrives.
typedef struct { uint8_t bytes[16]; } tb_id;

typedef struct {
    char message[256];
    bool duplicate; // the torrent is already in the session
} tb_error;

typedef enum {
    TB_ENCRYPTION_PREFER = 0,
    TB_ENCRYPTION_REQUIRE = 1,
    TB_ENCRYPTION_DISABLE = 2,
} tb_encryption;

typedef struct {
    const char *listen_interfaces; // "0.0.0.0:6881,[::]:6881"
    int32_t download_limit;        // bytes/s, 0 = unlimited
    int32_t upload_limit;          // bytes/s, 0 = unlimited
    int32_t active_downloads;
    int32_t active_seeds;
    int32_t connections_limit;
    bool enable_dht;
    bool enable_lsd;
    bool enable_port_mapping;      // UPnP and NAT-PMP
    tb_encryption encryption;
} tb_settings;

typedef enum {
    TB_STATE_CHECKING = 0,
    TB_STATE_METADATA,
    TB_STATE_DOWNLOADING,
    TB_STATE_FINISHED, // all wanted files done, some files skipped
    TB_STATE_SEEDING,
} tb_state;

typedef struct {
    tb_id id;
    const char *name;
    const char *save_path;
    const char *error;    // NULL when healthy
    tb_state state;
    bool paused;
    bool auto_managed;    // paused && auto_managed means "queued"
    bool sequential;
    bool has_metadata;
    double progress;      // 0...1
    int64_t size_wanted;
    int64_t size_done;
    int64_t uploaded;     // all time
    int64_t downloaded;   // all time
    int32_t download_rate;
    int32_t upload_rate;
    int32_t seeds;        // connected
    int32_t peers;        // connected, seeds included
    int32_t queue_position; // -1 when not queued for download
    int64_t added_time;     // unix seconds
    int64_t completed_time; // unix seconds, 0 if not complete
} tb_status;

typedef enum {
    TB_EVENT_STATUS,          // status
    TB_EVENT_METADATA,        // id
    TB_EVENT_FINISHED,        // id; only for downloads completed in this session
    TB_EVENT_RESUME_DATA,     // id, data, data_len
    TB_EVENT_ERROR,           // id, message
    TB_EVENT_REMOVED,         // id; libtorrent is done with the torrent's files
    TB_EVENT_MOVED,           // id
    TB_EVENT_MOVE_FAILED,     // id, message
    TB_EVENT_LISTENING,       // port
    TB_EVENT_LISTEN_FAILED,   // message
} tb_event_type;

typedef struct {
    tb_event_type type;
    tb_id id;
    const tb_status *status;
    const char *message;
    const uint8_t *data;
    size_t data_len;
    int32_t port;
} tb_event;

typedef struct {
    int32_t index;
    const char *path;
    int64_t size;
    int64_t done;
    int32_t priority; // 0 = skip, 1 = low, 4 = normal, 7 = high
} tb_file;

typedef struct {
    const char *address;
    const char *client;
    double progress;
    int32_t download_rate;
    int32_t upload_rate;
    bool encrypted;
    bool seed;
} tb_peer;

typedef struct {
    const char *url;
    const char *message; // last error or tracker message, may be empty
    int32_t tier;
    int32_t fails;
    bool working;
    bool updating;
} tb_tracker;

typedef enum {
    TB_SOURCE_TORRENT,
    TB_SOURCE_MAGNET,
    TB_SOURCE_RESUME,   // a torrent from an earlier session, options ignored
    TB_SOURCE_SNAPSHOT, // tb_torrent_snapshot output, added as a new torrent
} tb_source;

typedef struct {
    const char *save_path;
    bool paused;
    bool sequential;
    /// Fetch a magnet link's metadata but download none of its files.
    bool metadata_only;
    /// File indexes not to download. Ignored until metadata is known.
    const int32_t *skipped_files;
    size_t skipped_count;
} tb_add_options;

typedef void (*tb_notify_fn)(void *ctx);
typedef void (*tb_event_fn)(void *ctx, const tb_event *event);
typedef void (*tb_file_fn)(void *ctx, const tb_file *file);
typedef void (*tb_peer_fn)(void *ctx, const tb_peer *peer);
typedef void (*tb_tracker_fn)(void *ctx, const tb_tracker *tracker);
typedef void (*tb_data_fn)(void *ctx, const uint8_t *data, size_t len);

/// `state` is what tb_session_save_state produced earlier, or NULL.
/// `notify` fires on a libtorrent thread when events are waiting. It must not
/// call back into this API; schedule a tb_session_drain instead.
tb_session *tb_session_create(const tb_settings *settings,
                              const uint8_t *state, size_t state_len,
                              tb_notify_fn notify, void *ctx, tb_error *err);
/// Blocks while trackers are told we are leaving (a few seconds at most).
/// `notify` will not be called again once this returns.
void tb_session_destroy(tb_session *s);

void tb_session_apply(tb_session *s, const tb_settings *settings);
/// Holds every torrent, leaving each one's own paused flag alone.
void tb_session_pause(tb_session *s);
void tb_session_resume(tb_session *s);
void tb_session_drain(tb_session *s, tb_event_fn fn, void *ctx);
/// Asks for a TB_EVENT_STATUS for each torrent that changed since the last call.
void tb_session_post_updates(tb_session *s);
void tb_session_save_state(tb_session *s, tb_data_fn fn, void *ctx);
/// Requests TB_EVENT_RESUME_DATA for every torrent with unsaved changes.
void tb_session_save_all(tb_session *s);
/// Resume-data requests still unanswered. Falls only while draining.
int32_t tb_session_pending_saves(const tb_session *s);
/// The global rate limits in force, in bytes/s.
void tb_session_limits(const tb_session *s, int32_t *download, int32_t *upload);

bool tb_torrent_add(tb_session *s, tb_id id, tb_source source,
                    const uint8_t *data, size_t len,
                    const tb_add_options *options, tb_error *err);
/// Reads a torrent without adding it. Needs no session.
bool tb_inspect(tb_source source, const uint8_t *data, size_t len,
                tb_data_fn name, tb_file_fn file, void *ctx, tb_error *err);
/// The torrent with its metadata and known peers, for TB_SOURCE_SNAPSHOT.
void tb_torrent_snapshot(tb_session *s, tb_id id, tb_data_fn fn, void *ctx);
void tb_torrent_set_queue_position(tb_session *s, tb_id id, int32_t position);
/// Keeps the downloaded files. TB_EVENT_REMOVED follows once they are closed.
bool tb_torrent_remove(tb_session *s, tb_id id);
/// Moves the files to another folder, without replacing any already there.
/// Answered by TB_EVENT_MOVED or TB_EVENT_MOVE_FAILED, unless this returns false.
bool tb_torrent_move(tb_session *s, tb_id id, const char *folder);
void tb_torrent_pause(tb_session *s, tb_id id);
void tb_torrent_resume(tb_session *s, tb_id id);
void tb_torrent_recheck(tb_session *s, tb_id id);
void tb_torrent_reannounce(tb_session *s, tb_id id);
void tb_torrent_set_sequential(tb_session *s, tb_id id, bool on);
void tb_torrent_set_file_priority(tb_session *s, tb_id id, int32_t file, int32_t priority);
void tb_torrent_save(tb_session *s, tb_id id);

void tb_torrent_files(tb_session *s, tb_id id, tb_file_fn fn, void *ctx);
void tb_torrent_peers(tb_session *s, tb_id id, tb_peer_fn fn, void *ctx);
void tb_torrent_trackers(tb_session *s, tb_id id, tb_tracker_fn fn, void *ctx);
void tb_torrent_magnet(tb_session *s, tb_id id, tb_data_fn fn, void *ctx);

const char *tb_libtorrent_version(void);

#ifdef __cplusplus
}
#endif
#endif
