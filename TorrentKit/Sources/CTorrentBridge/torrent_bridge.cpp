#include "torrent_bridge.h"

#include <algorithm>
#include <array>
#include <cstdio>
#include <cstring>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/announce_entry.hpp>
#include <libtorrent/error_code.hpp>
#include <libtorrent/fingerprint.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/peer_info.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/session_params.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/torrent_flags.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/version.hpp>
#include <libtorrent/write_resume_data.hpp>

namespace {

using Key = std::array<std::uint8_t, 16>;

Key key(tb_id id) {
    Key k;
    std::memcpy(k.data(), id.bytes, k.size());
    return k;
}

// Reachable from libtorrent through the torrent's userdata pointer, so alerts
// can be mapped back to our ids without a lookup by info-hash.
struct Entry {
    tb_id id;
    lt::torrent_handle handle;
    bool removed = false;
    // Set while waiting for a removed torrent's files to be closed. By then its
    // handle has expired, so the hash is the only way to recognize it.
    lt::info_hash_t closing{};
};

void set_error(tb_error *err, const char *message) {
    if (err) std::snprintf(err->message, sizeof err->message, "%s", message);
}

lt::settings_pack make_pack(const tb_settings &c) {
    using sp = lt::settings_pack;
    lt::settings_pack p;
    p.set_str(sp::user_agent, "Drift/0.1 libtorrent/" LIBTORRENT_VERSION);
    p.set_str(sp::peer_fingerprint, lt::generate_fingerprint("DF", 0, 1));
    p.set_int(sp::alert_mask, lt::alert_category::error | lt::alert_category::status
                                  | lt::alert_category::storage);
    p.set_int(sp::alert_queue_size, 10000);
    p.set_int(sp::stop_tracker_timeout, 2);

    p.set_str(sp::listen_interfaces, c.listen_interfaces ? c.listen_interfaces : "");
    p.set_int(sp::download_rate_limit, c.download_limit);
    p.set_int(sp::upload_rate_limit, c.upload_limit);
    p.set_int(sp::active_downloads, c.active_downloads);
    p.set_int(sp::active_seeds, c.active_seeds);
    // active_limit caps both together and would otherwise silently win.
    p.set_int(sp::active_limit, c.active_downloads < 0 || c.active_seeds < 0
                                    ? -1 : c.active_downloads + c.active_seeds);
    p.set_int(sp::connections_limit, c.connections_limit);
    p.set_bool(sp::enable_dht, c.enable_dht);
    p.set_bool(sp::enable_lsd, c.enable_lsd);
    p.set_bool(sp::enable_upnp, c.enable_port_mapping);
    p.set_bool(sp::enable_natpmp, c.enable_port_mapping);

    int const policy = c.encryption == TB_ENCRYPTION_REQUIRE ? sp::pe_forced
        : c.encryption == TB_ENCRYPTION_DISABLE ? sp::pe_disabled : sp::pe_enabled;
    p.set_int(sp::out_enc_policy, policy);
    p.set_int(sp::in_enc_policy, policy);
    p.set_int(sp::allowed_enc_level,
              c.encryption == TB_ENCRYPTION_REQUIRE ? sp::pe_rc4 : sp::pe_both);
    return p;
}

lt::add_torrent_params parse(tb_source source, const uint8_t *data, size_t len) {
    lt::span<char const> const buf(reinterpret_cast<char const *>(data),
                                   static_cast<std::ptrdiff_t>(len));
    switch (source) {
        case TB_SOURCE_MAGNET:
            return lt::parse_magnet_uri(lt::string_view(buf.data(), std::size_t(buf.size())));
        case TB_SOURCE_RESUME:
        case TB_SOURCE_SNAPSHOT: return lt::read_resume_data(buf);
        default: return lt::load_torrent_buffer(buf);
    }
}

tb_state map_state(lt::torrent_status::state_t s) {
    switch (s) {
        case lt::torrent_status::downloading_metadata: return TB_STATE_METADATA;
        case lt::torrent_status::downloading: return TB_STATE_DOWNLOADING;
        case lt::torrent_status::finished: return TB_STATE_FINISHED;
        case lt::torrent_status::seeding: return TB_STATE_SEEDING;
        default: return TB_STATE_CHECKING;
    }
}

} // namespace

struct tb_session {
    std::unique_ptr<lt::session> ses;
    std::map<Key, Entry *> live;
    // Entries outlive removal because alerts already in flight may point at them.
    std::vector<std::unique_ptr<Entry>> entries;
    int pending_saves = 0;

    Entry *find(tb_id id) const {
        auto it = live.find(key(id));
        return it == live.end() ? nullptr : it->second;
    }

    void save(Entry &e, lt::resume_data_flags_t flags) {
        e.handle.save_resume_data(flags | lt::torrent_handle::save_info_dict);
        ++pending_saves;
    }

    // Handles expire asynchronously and then throw on use. That is routine, not
    // exceptional, so every per-torrent operation goes through here.
    template <typename F> bool with(tb_id id, F &&f) {
        Entry *e = find(id);
        if (!e) return false;
        try { f(*e); return true; } catch (std::exception const &) { return false; }
    }
};

namespace {

// Null for torrents that are gone or were removed by the user.
Entry *entry_of(lt::torrent_handle const &h) {
    if (!h.is_valid()) return nullptr;
    auto *e = h.userdata().get<Entry>();
    return e && !e->removed ? e : nullptr;
}

void emit_status(lt::torrent_status const &st, tb_event_fn fn, void *ctx) {
    Entry *e = entry_of(st.handle);
    if (!e) return;

    std::string const error = st.errc ? st.errc.message() : std::string();
    tb_status s{};
    s.id = e->id;
    s.name = st.name.c_str();
    s.save_path = st.save_path.c_str();
    s.error = st.errc ? error.c_str() : nullptr;
    s.state = map_state(st.state);
    s.paused = bool(st.flags & lt::torrent_flags::paused);
    s.auto_managed = bool(st.flags & lt::torrent_flags::auto_managed);
    s.sequential = bool(st.flags & lt::torrent_flags::sequential_download);
    s.has_metadata = st.has_metadata;
    s.progress = st.progress_ppm / 1e6;
    s.size_wanted = st.total_wanted;
    s.size_done = st.total_wanted_done;
    s.uploaded = st.all_time_upload;
    s.downloaded = st.all_time_download;
    s.download_rate = st.download_payload_rate;
    s.upload_rate = st.upload_payload_rate;
    s.seeds = st.num_seeds;
    s.peers = st.num_peers;
    s.queue_position = static_cast<int>(st.queue_position);
    s.added_time = st.added_time;
    s.completed_time = st.completed_time;

    tb_event ev{};
    ev.type = TB_EVENT_STATUS;
    ev.id = e->id;
    ev.status = &s;
    fn(ctx, &ev);
}

void emit_message(tb_event_type type, tb_id id, std::string const &msg,
                  tb_event_fn fn, void *ctx) {
    tb_event ev{};
    ev.type = type;
    ev.id = id;
    ev.message = msg.c_str();
    fn(ctx, &ev);
}

void emit_removed(tb_session &s, lt::info_hash_t const &hash, tb_event_fn fn, void *ctx) {
    for (auto const &e : s.entries) {
        if (!e->removed || e->closing == lt::info_hash_t() || e->closing != hash) continue;
        e->closing = {};
        tb_event ev{};
        ev.type = TB_EVENT_REMOVED;
        ev.id = e->id;
        fn(ctx, &ev);
        return;
    }
}

void handle_alert(tb_session &s, lt::alert *a, tb_event_fn fn, void *ctx) {
    if (auto *u = lt::alert_cast<lt::state_update_alert>(a)) {
        for (auto const &st : u->status) emit_status(st, fn, ctx);
    } else if (auto *r = lt::alert_cast<lt::save_resume_data_alert>(a)) {
        --s.pending_saves;
        // Skipping removed torrents stops a late save from resurrecting them.
        if (Entry *e = entry_of(r->handle)) {
            auto const buf = lt::write_resume_data_buf(r->params);
            tb_event ev{};
            ev.type = TB_EVENT_RESUME_DATA;
            ev.id = e->id;
            ev.data = reinterpret_cast<std::uint8_t const *>(buf.data());
            ev.data_len = buf.size();
            fn(ctx, &ev);
        }
    } else if (auto *f = lt::alert_cast<lt::save_resume_data_failed_alert>(a)) {
        --s.pending_saves;
        Entry *e = entry_of(f->handle);
        if (e && f->error != lt::errors::resume_data_not_modified)
            emit_message(TB_EVENT_ERROR, e->id, f->error.message(), fn, ctx);
    } else if (auto *m = lt::alert_cast<lt::metadata_received_alert>(a)) {
        if (Entry *e = entry_of(m->handle)) {
            tb_event ev{};
            ev.type = TB_EVENT_METADATA;
            ev.id = e->id;
            fn(ctx, &ev);
        }
    } else if (auto *d = lt::alert_cast<lt::torrent_finished_alert>(a)) {
        // Also posted when an already complete torrent is loaded at launch.
        Entry *e = entry_of(d->handle);
        if (e && d->handle.status({}).total_payload_download > 0) {
            tb_event ev{};
            ev.type = TB_EVENT_FINISHED;
            ev.id = e->id;
            fn(ctx, &ev);
        }
    } else if (auto *t = lt::alert_cast<lt::torrent_error_alert>(a)) {
        if (Entry *e = entry_of(t->handle))
            emit_message(TB_EVENT_ERROR, e->id, t->error.message(), fn, ctx);
    } else if (auto *x = lt::alert_cast<lt::torrent_deleted_alert>(a)) {
        emit_removed(s, x->info_hashes, fn, ctx);
    } else if (auto *xf = lt::alert_cast<lt::torrent_delete_failed_alert>(a)) {
        // Only the hidden part file was to be deleted, so failing is harmless.
        emit_removed(s, xf->info_hashes, fn, ctx);
    } else if (auto *mv = lt::alert_cast<lt::storage_moved_alert>(a)) {
        if (Entry *e = entry_of(mv->handle)) {
            tb_event ev{};
            ev.type = TB_EVENT_MOVED;
            ev.id = e->id;
            fn(ctx, &ev);
        }
    } else if (auto *mf = lt::alert_cast<lt::storage_moved_failed_alert>(a)) {
        // libtorrent leaves the error empty when a file is in the way.
        if (Entry *e = entry_of(mf->handle))
            emit_message(TB_EVENT_MOVE_FAILED, e->id, mf->error ? mf->error.message()
                : "That folder already has a file with the same name.", fn, ctx);
    } else if (auto *l = lt::alert_cast<lt::listen_succeeded_alert>(a)) {
        tb_event ev{};
        ev.type = TB_EVENT_LISTENING;
        ev.port = l->port;
        fn(ctx, &ev);
    } else if (auto *lf = lt::alert_cast<lt::listen_failed_alert>(a)) {
        emit_message(TB_EVENT_LISTEN_FAILED, tb_id{}, lf->message(), fn, ctx);
    }
}

} // namespace

extern "C" {

tb_session *tb_session_create(const tb_settings *settings, const uint8_t *state,
                              size_t state_len, tb_notify_fn notify, void *ctx,
                              tb_error *err) {
    try {
        lt::session_params params;
        if (state && state_len > 0) {
            try {
                params = lt::read_session_params(
                    {reinterpret_cast<char const *>(state), static_cast<std::ptrdiff_t>(state_len)},
                    lt::session_handle::save_dht_state);
            } catch (std::exception const &) {
                params = lt::session_params(); // corrupt state only costs a DHT bootstrap
            }
        }
        params.settings = make_pack(*settings);

        auto s = std::make_unique<tb_session>();
        s->ses = std::make_unique<lt::session>(std::move(params));
        if (notify) s->ses->set_alert_notify([notify, ctx] { notify(ctx); });
        return s.release();
    } catch (std::exception const &e) {
        set_error(err, e.what());
        return nullptr;
    }
}

void tb_session_destroy(tb_session *s) {
    if (!s) return;
    try { s->ses->set_alert_notify([] {}); } catch (std::exception const &) {}
    s->ses.reset(); // joins libtorrent's threads
    delete s;
}

void tb_session_apply(tb_session *s, const tb_settings *settings) {
    try { s->ses->apply_settings(make_pack(*settings)); } catch (std::exception const &) {}
}

void tb_session_pause(tb_session *s) {
    try { s->ses->pause(); } catch (std::exception const &) {}
}

void tb_session_resume(tb_session *s) {
    try { s->ses->resume(); } catch (std::exception const &) {}
}

void tb_session_drain(tb_session *s, tb_event_fn fn, void *ctx) {
    std::vector<lt::alert *> alerts;
    try { s->ses->pop_alerts(&alerts); } catch (std::exception const &) { return; }
    for (lt::alert *a : alerts) {
        // One bad alert must not cost us the rest of the batch.
        try { handle_alert(*s, a, fn, ctx); } catch (std::exception const &) {}
    }
}

void tb_session_post_updates(tb_session *s) {
    try {
        s->ses->post_torrent_updates(lt::torrent_handle::query_name
                                     | lt::torrent_handle::query_save_path);
    } catch (std::exception const &) {}
}

void tb_session_save_state(tb_session *s, tb_data_fn fn, void *ctx) {
    try {
        auto const buf = lt::write_session_params_buf(
            s->ses->session_state(lt::session_handle::save_dht_state),
            lt::session_handle::save_dht_state);
        fn(ctx, reinterpret_cast<std::uint8_t const *>(buf.data()), buf.size());
    } catch (std::exception const &) {}
}

void tb_session_save_all(tb_session *s) {
    for (auto &[k, e] : s->live) {
        try { s->save(*e, lt::torrent_handle::only_if_modified); } catch (std::exception const &) {}
    }
}

int32_t tb_session_pending_saves(const tb_session *s) { return s->pending_saves; }

void tb_session_limits(const tb_session *s, int32_t *download, int32_t *upload) {
    try {
        auto const p = s->ses->get_settings();
        *download = p.get_int(lt::settings_pack::download_rate_limit);
        *upload = p.get_int(lt::settings_pack::upload_rate_limit);
    } catch (std::exception const &) {}
}

bool tb_inspect(tb_source source, const uint8_t *data, size_t len,
                tb_data_fn name, tb_file_fn file, void *ctx, tb_error *err) {
    try {
        auto const p = parse(source, data, len);
        if (!p.ti) { set_error(err, "The torrent has no file list"); return false; }
        std::string const title = p.ti->name();
        name(ctx, reinterpret_cast<std::uint8_t const *>(title.data()), title.size());
        auto const &fs = p.ti->layout();
        for (lt::file_index_t const i : fs.file_range()) {
            if (fs.pad_file_at(i)) continue;
            std::string const path = fs.file_path(i);
            tb_file f{};
            f.index = static_cast<int>(i);
            f.path = path.c_str();
            f.size = fs.file_size(i);
            f.priority = 4;
            file(ctx, &f);
        }
        return true;
    } catch (std::exception const &e) {
        set_error(err, e.what());
        return false;
    }
}

bool tb_torrent_add(tb_session *s, tb_id id, tb_source source, const uint8_t *data,
                    size_t len, const tb_add_options *options, tb_error *err) {
    if (s->find(id)) { set_error(err, "Torrent id already in use"); return false; }
    try {
        lt::add_torrent_params p = parse(source, data, len);
        if (source == TB_SOURCE_SNAPSHOT) {
            // Keep the metadata, trackers and peers, nothing about its past state.
            p.flags = lt::torrent_flags::default_flags;
            p.file_priorities.clear();
            p.piece_priorities.clear();
            p.added_time = 0;
        }
        if (source != TB_SOURCE_RESUME) {
            p.save_path = options->save_path ? options->save_path : "";
            if (options->metadata_only) {
                // Outside the queue, so it isn't held up by other downloads.
                p.flags |= lt::torrent_flags::default_dont_download;
                p.flags &= ~(lt::torrent_flags::paused | lt::torrent_flags::auto_managed);
            } else if (options->paused) {
                p.flags |= lt::torrent_flags::paused;
                p.flags &= ~lt::torrent_flags::auto_managed;
            } else {
                p.flags |= lt::torrent_flags::auto_managed;
            }
            if (options->sequential) p.flags |= lt::torrent_flags::sequential_download;
            if (p.ti && options->skipped_count > 0) {
                p.file_priorities.resize(std::size_t(p.ti->num_files()), lt::default_priority);
                for (std::size_t i = 0; i < options->skipped_count; ++i) {
                    auto const n = options->skipped_files[i];
                    if (n >= 0 && n < p.ti->num_files())
                        p.file_priorities[std::size_t(n)] = lt::dont_download;
                }
            }
        }
        p.flags |= lt::torrent_flags::duplicate_is_error | lt::torrent_flags::update_subscribe;

        auto entry = std::make_unique<Entry>();
        entry->id = id;
        p.userdata = lt::client_data_t(entry.get());

        lt::error_code ec;
        entry->handle = s->ses->add_torrent(std::move(p), ec);
        if (ec) {
            set_error(err, ec.message().c_str());
            if (err) err->duplicate = ec == lt::errors::duplicate_torrent;
            return false;
        }

        s->live[key(id)] = entry.get();
        s->entries.push_back(std::move(entry));
        return true;
    } catch (std::exception const &e) {
        set_error(err, e.what());
        return false;
    }
}

bool tb_torrent_remove(tb_session *s, tb_id id) {
    Entry *e = s->find(id);
    if (!e) return false;
    e->removed = true;
    s->live.erase(key(id));
    try {
        e->closing = e->handle.info_hashes();
        s->ses->remove_torrent(e->handle, lt::session_handle::delete_partfile);
    } catch (std::exception const &) {}
    return true;
}

bool tb_torrent_move(tb_session *s, tb_id id, const char *folder) {
    return s->with(id, [folder](Entry &e) {
        e.handle.move_storage(folder, lt::move_flags_t::fail_if_exist);
    });
}

void tb_torrent_pause(tb_session *s, tb_id id) {
    s->with(id, [](Entry &e) {
        // While auto-managed, libtorrent's queue would start it again.
        e.handle.unset_flags(lt::torrent_flags::auto_managed);
        e.handle.pause(lt::torrent_handle::graceful_pause);
    });
}

void tb_torrent_resume(tb_session *s, tb_id id) {
    s->with(id, [](Entry &e) {
        e.handle.clear_error();
        e.handle.set_flags(lt::torrent_flags::auto_managed);
        e.handle.resume();
    });
}

void tb_torrent_recheck(tb_session *s, tb_id id) {
    s->with(id, [](Entry &e) { e.handle.force_recheck(); });
}

void tb_torrent_reannounce(tb_session *s, tb_id id) {
    s->with(id, [](Entry &e) {
        e.handle.force_reannounce();
        e.handle.force_dht_announce();
    });
}

void tb_torrent_set_sequential(tb_session *s, tb_id id, bool on) {
    s->with(id, [on](Entry &e) {
        if (on) e.handle.set_flags(lt::torrent_flags::sequential_download);
        else e.handle.unset_flags(lt::torrent_flags::sequential_download);
    });
}

void tb_torrent_set_file_priority(tb_session *s, tb_id id, int32_t file, int32_t priority) {
    s->with(id, [=](Entry &e) {
        auto const ti = e.handle.torrent_file();
        if (!ti || file < 0 || file >= ti->num_files()) return;
        e.handle.file_priority(lt::file_index_t(file),
            lt::download_priority_t(std::uint8_t(std::clamp(priority, 0, 7))));
    });
}

void tb_torrent_set_queue_position(tb_session *s, tb_id id, int32_t position) {
    s->with(id, [=](Entry &e) {
        e.handle.queue_position_set(lt::queue_position_t(std::max(position, 0)));
    });
}

void tb_torrent_snapshot(tb_session *s, tb_id id, tb_data_fn fn, void *ctx) {
    s->with(id, [=](Entry &e) {
        auto const buf = lt::write_resume_data_buf(
            e.handle.get_resume_data(lt::torrent_handle::save_info_dict));
        fn(ctx, reinterpret_cast<std::uint8_t const *>(buf.data()), buf.size());
    });
}

void tb_torrent_save(tb_session *s, tb_id id) {
    s->with(id, [s](Entry &e) { s->save(e, {}); });
}

void tb_torrent_files(tb_session *s, tb_id id, tb_file_fn fn, void *ctx) {
    s->with(id, [=](Entry &e) {
        auto const ti = e.handle.torrent_file();
        if (!ti) return;
        auto const &fs = ti->layout();
        auto const done = e.handle.file_progress(lt::torrent_handle::piece_granularity);
        auto const prio = e.handle.get_file_priorities();
        for (lt::file_index_t const i : fs.file_range()) {
            if (fs.pad_file_at(i)) continue; // alignment filler, not a real file
            auto const n = std::size_t(static_cast<int>(i));
            std::string const path = fs.file_path(i);
            tb_file f{};
            f.index = static_cast<int>(i);
            f.path = path.c_str();
            f.size = fs.file_size(i);
            f.done = n < done.size() ? done[n] : 0;
            f.priority = n < prio.size() ? static_cast<std::uint8_t>(prio[n]) : 4;
            fn(ctx, &f);
        }
    });
}

void tb_torrent_peers(tb_session *s, tb_id id, tb_peer_fn fn, void *ctx) {
    s->with(id, [=](Entry &e) {
        std::vector<lt::peer_info> peers;
        e.handle.get_peer_info(peers);
        for (auto const &pi : peers) {
            if (pi.flags & (lt::peer_info::connecting | lt::peer_info::handshake)) continue;
            auto const ep = pi.remote_endpoint();
            std::string const host = ep.address().to_string();
            std::string const addr = (ep.address().is_v6() ? "[" + host + "]" : host)
                + ":" + std::to_string(ep.port());
            tb_peer p{};
            p.address = addr.c_str();
            p.client = pi.client.c_str();
            p.progress = pi.progress_ppm / 1e6;
            p.download_rate = pi.payload_down_speed;
            p.upload_rate = pi.payload_up_speed;
            p.encrypted = bool(pi.flags & lt::peer_info::rc4_encrypted);
            p.seed = bool(pi.flags & lt::peer_info::seed);
            fn(ctx, &p);
        }
    });
}

void tb_torrent_trackers(tb_session *s, tb_id id, tb_tracker_fn fn, void *ctx) {
    s->with(id, [=](Entry &e) {
        for (auto const &ae : e.handle.trackers()) {
            // libtorrent tracks each (listen socket, protocol version) pair.
            // Collapse them: working if any works, else the most recent problem.
            bool working = false, updating = false;
            int fails = 0;
            std::string message;
            for (auto const &ep : ae.endpoints) {
                for (auto const &ih : ep.info_hashes) {
                    updating |= ih.updating;
                    fails = std::max(fails, int(ih.fails));
                    if (ih.start_sent && ih.fails == 0) working = true;
                    if (!ih.message.empty()) message = ih.message;
                    else if (ih.last_error) message = ih.last_error.message();
                }
            }
            tb_tracker t{};
            t.url = ae.url.c_str();
            t.message = message.c_str();
            t.tier = ae.tier;
            t.fails = working ? 0 : fails;
            t.working = working;
            t.updating = updating;
            fn(ctx, &t);
        }
    });
}

void tb_torrent_magnet(tb_session *s, tb_id id, tb_data_fn fn, void *ctx) {
    s->with(id, [=](Entry &e) {
        std::string const uri = lt::make_magnet_uri(e.handle.get_resume_data(
            lt::torrent_handle::save_info_dict));
        fn(ctx, reinterpret_cast<std::uint8_t const *>(uri.data()), uri.size());
    });
}

const char *tb_libtorrent_version(void) { return lt::version(); }

} // extern "C"
