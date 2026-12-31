#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>

#include "transcribe.h"

#include <fcntl.h>
#include <malloc/malloc.h>
#include <pthread/qos.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <functional>
#include <memory>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace {

using Clock = std::chrono::steady_clock;
constexpr int64_t kSyntheticEventTag = 0x564F5831;  // 'VOX1'

inline long long ms_since(Clock::time_point t) {
    return std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t).count();
}

void vlog(const char * fmt, ...) {
    struct timeval tv{};
    gettimeofday(&tv, nullptr);
    struct tm tm_now{};
    localtime_r(&tv.tv_sec, &tm_now);
    std::fprintf(stderr, "%02d:%02d:%02d.%03d vox: ",
                 tm_now.tm_hour, tm_now.tm_min, tm_now.tm_sec, static_cast<int>(tv.tv_usec / 1000));
    va_list ap;
    va_start(ap, fmt);
    std::vfprintf(stderr, fmt, ap);
    va_end(ap);
    std::fputc('\n', stderr);
    std::fflush(stderr);
}

std::string expand_tilde(const std::string & p) {
    if (!p.empty() && p[0] == '~') {
        if (const char * home = std::getenv("HOME")) return std::string(home) + p.substr(1);
    }
    return p;
}

std::string trim_ws(const std::string & s) {
    size_t a = 0, b = s.size();
    while (a < b && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r' || s[a] == '\n')) ++a;
    while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r' || s[b - 1] == '\n')) --b;
    return s.substr(a, b - a);
}

std::string to_lower_ascii(std::string s) {
    for (char & c : s) if (c >= 'A' && c <= 'Z') c = static_cast<char>(c + ('a' - 'A'));
    return s;
}

std::string json_escape(const std::string & in) {
    std::string out;
    out.reserve(in.size() + 16);
    for (unsigned char c : in) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b";  break;
            case '\f': out += "\\f";  break;
            case '\n': out += "\\n";  break;
            case '\r': out += "\\r";  break;
            case '\t': out += "\\t";  break;
            default:
                if (c < 0x20) { char b[8]; std::snprintf(b, sizeof(b), "\\u%04x", c); out += b; }
                else out.push_back(static_cast<char>(c));
        }
    }
    return out;
}

struct Config {
    std::string model_path          = expand_tilde("~/.local/share/vox/models/parakeet-unified-en-0.6b-Q8_0.gguf");
    std::string ane_dir             = expand_tilde("~/.local/share/vox/models/parakeet-unified-en-0.6b.ane");
    std::string mic_uid             = "BuiltInMicrophoneDevice";
    bool        minimal_punctuation = true;
    bool        lowercase           = true;
    bool        clean_fillers       = true;
    bool        sounds              = true;
    float       sound_volume        = 0.35f;
    bool        double_tap_lock     = true;
    bool        live_transcript     = true;
    bool        show_menu_bar       = false;
    std::vector<std::string>                         vocabulary;
    std::vector<std::pair<std::string, std::string>> replacements;
};

std::string config_file_path()  { return expand_tilde("~/.config/vox/config.json"); }
std::string history_file_path() { return expand_tilde("~/.local/share/vox/history.ndjson"); }

Config load_config() {
    Config cfg;
    @autoreleasepool {
        NSData * data = [NSData dataWithContentsOfFile:@(config_file_path().c_str())];
        id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![obj isKindOfClass:[NSDictionary class]]) return cfg;
        NSDictionary * d = obj;
        auto get_str  = [&](NSString * k, std::string & v, bool tilde) {
            if ([d[k] isKindOfClass:[NSString class]]) v = tilde ? expand_tilde([d[k] UTF8String]) : [d[k] UTF8String];
        };
        auto get_bool = [&](NSString * k, bool & v) {
            if ([d[k] isKindOfClass:[NSNumber class]]) v = [d[k] boolValue];
        };
        get_str(@"model", cfg.model_path, true);
        get_str(@"ane_dir", cfg.ane_dir, true);
        get_str(@"mic_uid", cfg.mic_uid, false);
        get_bool(@"minimal_punctuation", cfg.minimal_punctuation);
        get_bool(@"lowercase", cfg.lowercase);
        get_bool(@"clean_fillers", cfg.clean_fillers);
        get_bool(@"sounds", cfg.sounds);
        get_bool(@"double_tap_lock", cfg.double_tap_lock);
        get_bool(@"live_transcript", cfg.live_transcript);
        get_bool(@"show_menu_bar", cfg.show_menu_bar);
        if ([d[@"sound_volume"] isKindOfClass:[NSNumber class]]) cfg.sound_volume = [d[@"sound_volume"] floatValue];
        if ([d[@"vocabulary"] isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *) d[@"vocabulary"]) {
                if ([item isKindOfClass:[NSString class]]) {
                    std::string t = trim_ws([item UTF8String]);
                    if (!t.empty()) cfg.vocabulary.push_back(std::move(t));
                }
            }
        }
        if ([d[@"replacements"] isKindOfClass:[NSDictionary class]]) {
            NSDictionary * reps = d[@"replacements"];
            for (id k in reps) {
                id v = reps[k];
                if ([k isKindOfClass:[NSString class]] && [v isKindOfClass:[NSString class]]) {
                    std::string ks = trim_ws([k UTF8String]), vs = trim_ws([v UTF8String]);
                    if (!ks.empty()) cfg.replacements.emplace_back(std::move(ks), std::move(vs));
                }
            }
        }
    }
    return cfg;
}

void save_config_toggles(const Config & cfg) {
    @autoreleasepool {
        NSString * path = @(config_file_path().c_str());
        NSData * data   = [NSData dataWithContentsOfFile:path];
        NSMutableDictionary * d = [NSMutableDictionary dictionary];
        if (data) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) [d addEntriesFromDictionary:obj];
        }
        d[@"minimal_punctuation"] = @(cfg.minimal_punctuation);
        d[@"lowercase"]           = @(cfg.lowercase);
        d[@"clean_fillers"]       = @(cfg.clean_fillers);
        d[@"sounds"]              = @(cfg.sounds);
        d[@"live_transcript"]     = @(cfg.live_transcript);
        if (NSData * out = [NSJSONSerialization dataWithJSONObject:d
                                                           options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                             error:nil]) {
            [out writeToFile:path atomically:YES];
        }
    }
}

bool is_word_char(char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
}

std::string apply_replacements(const std::string & in,
                               const std::vector<std::pair<std::string, std::string>> & reps) {
    if (reps.empty() || in.empty()) return in;
    std::string out = in;
    for (const auto & [k, v] : reps) {
        std::string needle = to_lower_ascii(k);
        if (needle.empty()) continue;
        std::string low = to_lower_ascii(out), next;
        next.reserve(out.size());
        for (size_t pos = 0; pos < out.size();) {
            size_t found = low.find(needle, pos);
            if (found == std::string::npos) { next.append(out, pos, std::string::npos); break; }
            size_t end = found + needle.size();
            if ((found == 0 || !is_word_char(out[found - 1])) && (end == out.size() || !is_word_char(out[end]))) {
                next.append(out, pos, found - pos).append(v);
                pos = end;
            } else {
                next.append(out, pos, found - pos + 1);
                pos = found + 1;
            }
        }
        out = std::move(next);
    }
    return out;
}

bool is_filler_word(const std::string & tok) {
    std::string low = to_lower_ascii(tok);
    while (!low.empty() && std::strchr(",.;!", low.back())) low.pop_back();
    return low == "uh" || low == "um" || low == "uhh" || low == "umm" || low == "uhhh" || low == "ummm";
}

bool looks_like_url_or_email(const std::string & tok) {
    std::string low = to_lower_ascii(tok);
    if (low.rfind("http://", 0) == 0 || low.rfind("https://", 0) == 0 || low.rfind("www.", 0) == 0) return true;
    size_t at = low.find('@');
    if (at != std::string::npos && at > 0 && at + 3 < low.size()) {
        size_t dot = low.find('.', at + 1);
        return dot != std::string::npos && dot > at + 1 && dot + 1 < low.size();
    }
    return false;
}

bool is_trim_punct(char c) { return c != '\0' && std::strchr(".,;:!\"'", c) != nullptr; }

bool is_smart_quote_at(const std::string & s, size_t off) {
    if (off + 3 > s.size()) return false;
    auto b0 = static_cast<uint8_t>(s[off]), b1 = static_cast<uint8_t>(s[off + 1]), b2 = static_cast<uint8_t>(s[off + 2]);
    return b0 == 0xE2 && b1 == 0x80 && (b2 == 0x9C || b2 == 0x9D || b2 == 0x98 || b2 == 0x99);
}

std::string clean_token_minimal_punct(std::string tok) {
    if (tok.empty()) return "";
    const bool url = looks_like_url_or_email(tok);
    if (!url) {
        while (!tok.empty()) {
            if (is_trim_punct(tok.front())) tok.erase(tok.begin());
            else if (is_smart_quote_at(tok, 0)) tok.erase(0, 3);
            else break;
        }
    }
    while (!tok.empty()) {
        if (is_trim_punct(tok.back())) tok.pop_back();
        else if (tok.size() >= 3 && is_smart_quote_at(tok, tok.size() - 3)) tok.resize(tok.size() - 3);
        else break;
    }
    if (url) return tok;
    while (tok.size() >= 2 && ((tok[tok.size() - 2] == '!' && tok.back() == '?') ||
                               (tok[tok.size() - 2] == '?' && tok.back() == '!'))) {
        tok.resize(tok.size() - 2);
        tok.push_back('?');
    }
    if (tok.size() >= 2 && (tok.back() == ')' || tok.back() == ']')) {
        char close = tok.back();
        tok.pop_back();
        while (!tok.empty() && std::strchr(".,;:!", tok.back())) tok.pop_back();
        tok.push_back(close);
    }
    bool only_punct = !tok.empty() && tok != "?";
    for (char c : tok) if (!is_trim_punct(c) && c != '?' && c != '-') { only_punct = false; break; }
    return only_punct ? "" : tok;
}

std::string postprocess_text(std::string text, const Config & cfg) {
    text = trim_ws(text);
    if (text.empty()) return "";
    text = apply_replacements(text, cfg.replacements);
    if (cfg.minimal_punctuation) {
        std::string no_dash;
        no_dash.reserve(text.size());
        for (size_t i = 0; i < text.size();) {
            if (i + 2 < text.size() && static_cast<uint8_t>(text[i]) == 0xE2 &&
                static_cast<uint8_t>(text[i + 1]) == 0x80 &&
                (static_cast<uint8_t>(text[i + 2]) == 0x93 || static_cast<uint8_t>(text[i + 2]) == 0x94)) {
                no_dash.push_back(' ');
                i += 3;
            } else {
                no_dash.push_back(text[i++]);
            }
        }
        text = std::move(no_dash);
    }
    if (cfg.clean_fillers || cfg.minimal_punctuation) {
        std::istringstream iss(text);
        std::string tok, joined;
        joined.reserve(text.size());
        while (iss >> tok) {
            if (cfg.clean_fillers && is_filler_word(tok)) continue;
            if (cfg.minimal_punctuation) {
                tok = clean_token_minimal_punct(std::move(tok));
                if (tok.empty()) continue;
            }
            if (tok == "?" && !joined.empty()) joined.push_back('?');
            else { if (!joined.empty()) joined.push_back(' '); joined.append(tok); }
        }
        text = std::move(joined);
    }
    if (cfg.lowercase) text = to_lower_ascii(std::move(text));
    return trim_ws(text);
}

void append_history_async(std::string app, std::string raw, std::string txt, int audio_ms, int infer_ms, int total_ms) {
    int64_t ts_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                        std::chrono::system_clock::now().time_since_epoch()).count();
    std::string line = "{\"ts\":" + std::to_string(ts_ms) + ",\"app\":\"" + json_escape(app) +
                       "\",\"raw\":\"" + json_escape(raw) + "\",\"text\":\"" + json_escape(txt) +
                       "\",\"audio_ms\":" + std::to_string(audio_ms) + ",\"infer_ms\":" + std::to_string(infer_ms) +
                       ",\"total_ms\":" + std::to_string(total_ms) + "}\n";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
        mkdir(expand_tilde("~/.local/share/vox").c_str(), 0700);
        int fd = open(history_file_path().c_str(), O_WRONLY | O_CREAT | O_APPEND, 0600);
        if (fd >= 0) { (void) write(fd, line.data(), line.size()); close(fd); }
    });
}

std::vector<std::string> load_recent_history(size_t max_items) {
    std::deque<std::string> ring;
    @autoreleasepool {
        std::ifstream f(history_file_path());
        std::string line;
        while (std::getline(f, line)) {
            if (line.empty()) continue;
            NSData * d = [NSData dataWithBytesNoCopy:line.data() length:line.size() freeWhenDone:NO];
            id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]] && [obj[@"text"] isKindOfClass:[NSString class]]) {
                std::string s = trim_ws([obj[@"text"] UTF8String]);
                if (!s.empty()) {
                    ring.push_back(std::move(s));
                    if (ring.size() > max_items) ring.pop_front();
                }
            }
        }
    }
    return {ring.rbegin(), ring.rend()};
}

// ============================================================================
// In-process ANE Parakeet Engine + Keepalive Prewarmer
// ============================================================================

extern "C" __attribute__((weak)) bool transcribe_parakeet_prewarm_ane(struct transcribe_session * session, int target_T);

enum class InputTarget { NativeEditable, MaybeEditable, NotEditable };

struct TargetProbe {
    std::mutex              mu;
    std::condition_variable cv;
    bool                    ready  = false;
    InputTarget             target = InputTarget::MaybeEditable;
    std::string             app_name;
    int                     ax_ms = 0;

    void finish(InputTarget t, std::string app, int ms) {
        { std::lock_guard<std::mutex> lk(mu); target = t; app_name = std::move(app); ax_ms = ms; ready = true; }
        cv.notify_all();
    }

    InputTarget wait(std::string & app_inout, int & ax_ms_out) {
        std::unique_lock<std::mutex> lk(mu);
        cv.wait_for(lk, std::chrono::milliseconds(20), [&] { return ready; });
        if (!ready) { ax_ms_out = 20; return InputTarget::MaybeEditable; }
        if (app_inout.empty() && !app_name.empty()) app_inout = app_name;
        ax_ms_out = ax_ms;
        return target;
    }
};

struct StageTimings { float mel_ms = 0, encode_ms = 0, decode_ms = 0; };

struct DictationJob {
    uint64_t                     session_id;
    std::vector<float>           pcm;
    size_t                       last_voice_sample;
    Clock::time_point            released_at;
    std::string                  front_app;
    int                          stop_ms;
    std::shared_ptr<TargetProbe> probe;
};

struct VoxEngine {
    struct transcribe_model *   model   = nullptr;
    struct transcribe_session * session = nullptr;

    std::mutex               mu;
    std::condition_variable  cv;
    bool                     stop              = false;
    bool                     recording_active  = false;
    uint64_t                 recording_sid     = 0;
    Clock::time_point        recording_started{};
    uint64_t                 last_live_sid     = 0;
    size_t                   last_live_samples = 0;
    bool                     last_live_settled = false;
    Clock::time_point        last_live_at{};
    std::string              last_live_raw, last_live_text;
    std::deque<DictationJob> queue;
    Clock::time_point        last_run{};
    bool                     has_run = false;
    std::vector<float>       live_buf;  // reused across live polls to avoid MALLOC_LARGE churn
    std::atomic<bool>        live_in_flight{false};
    std::atomic<bool>        live_is_settled{false};
    std::atomic<bool>        live_commit_pending{false};
    std::atomic<bool>        live_hard_cancel{false};

    std::mutex cfg_mu;
    Config     cfg;

    std::function<bool(uint64_t, size_t, size_t, std::vector<float> &, size_t &)> fetch_live_pcm;
    std::function<void(uint64_t, std::string)> on_live_text;
    std::function<void(uint64_t, std::string, std::string, std::string, int, int, int, StageTimings,
                       std::shared_ptr<TargetProbe>, Clock::time_point)> on_result;
    std::thread worker;

    static bool abort_cb(void * ud) {
        auto * self = static_cast<VoxEngine *>(ud);
        if (!self->live_in_flight.load(std::memory_order_acquire)) return false;
        if (self->live_hard_cancel.load(std::memory_order_acquire)) return true;
        return self->live_commit_pending.load(std::memory_order_acquire) &&
               !self->live_is_settled.load(std::memory_order_acquire);
    }

    bool load(const Config & c) {
        @autoreleasepool {
            { std::lock_guard<std::mutex> lk(cfg_mu); cfg = c; }
            if (!c.ane_dir.empty()) setenv("TRANSCRIBE_PARAKEET_ANE_DIR", c.ane_dir.c_str(), 0);
            struct transcribe_model_load_params lp;
            transcribe_model_load_params_init(&lp);
            lp.backend = TRANSCRIBE_BACKEND_AUTO;
            if (transcribe_status st = transcribe_model_load_file(c.model_path.c_str(), &lp, &model);
                st != TRANSCRIBE_OK || !model) {
                vlog("failed to load model %s (status=%d)", c.model_path.c_str(), static_cast<int>(st));
                return false;
            }
            struct transcribe_session_params sp;
            transcribe_session_params_init(&sp);
            sp.n_threads = 4;
            if (transcribe_status st = transcribe_session_init(model, &sp, &session);
                st != TRANSCRIBE_OK || !session) {
                vlog("failed to init session (status=%d)", static_cast<int>(st));
                return false;
            }
            transcribe_set_abort_callback(session, &VoxEngine::abort_cb, this);
            prewarm_sync(32, true);
            prewarm_sync(144, true);
            // Compile & cache VocabularyBias + warm decoder once at startup
            int dummy_ms = 0;
            StageTimings dummy_stg{};
            (void) run_once(std::vector<float>(8000, 0.0f), c, dummy_ms, &dummy_stg);
        }
        malloc_zone_pressure_relief(nullptr, 0);
        return true;
    }

    void start_worker() {
        worker = std::thread([this] {
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
            loop();
        });
    }

    void shutdown() {
        { std::lock_guard<std::mutex> lk(mu); stop = true; }
        live_hard_cancel.store(true, std::memory_order_release);
        cv.notify_all();
        if (worker.joinable()) worker.join();
        if (session) { transcribe_session_free(session); session = nullptr; }
        if (model)   { transcribe_model_free(model);     model   = nullptr; }
    }

    void update_config(const Config & c) { std::lock_guard<std::mutex> lk(cfg_mu); cfg = c; }

    void notify_recording_started(uint64_t sid) {
        live_commit_pending.store(false, std::memory_order_release);
        live_hard_cancel.store(false, std::memory_order_release);
        live_is_settled.store(false, std::memory_order_release);
        {
            std::lock_guard<std::mutex> lk(mu);
            recording_active  = true;
            recording_sid     = sid;
            recording_started = last_live_at = Clock::now();
            last_live_sid     = 0;
            last_live_samples = 0;
            last_live_settled = false;
            last_live_raw.clear();
            last_live_text.clear();
        }
        cv.notify_one();
    }

    void notify_commit_pending() {
        live_commit_pending.store(true, std::memory_order_release);
    }

    void notify_recording_cancelled() {
        live_hard_cancel.store(true, std::memory_order_release);
        std::lock_guard<std::mutex> lk(mu);
        recording_active = false;
    }

    void enqueue(DictationJob job) {
        live_commit_pending.store(true, std::memory_order_release);
        { std::lock_guard<std::mutex> lk(mu); recording_active = false; queue.push_back(std::move(job)); }
        cv.notify_one();
    }

    static int prewarm_target_T(long long held_ms) {
        if (held_ms < 2000) return 32;
        if (held_ms < 3800) return 60;
        if (held_ms < 7200) return 100;
        return 144;
    }

    void prewarm_sync(int target_T, bool force, bool double_wake = false) {
        if (!force && has_run && ms_since(last_run) < 900) return;
        auto t0 = Clock::now();
        bool ok = transcribe_parakeet_prewarm_ane ? transcribe_parakeet_prewarm_ane(session, target_T) : false;
        if (ok && double_wake) transcribe_parakeet_prewarm_ane(session, target_T);
        if (!ok) {
            std::vector<float> sil(target_T > 60 ? 80000 : 24000, 0.0f);
            struct transcribe_run_params rp;
            transcribe_run_params_init(&rp);
            rp.timestamps = TRANSCRIBE_TIMESTAMPS_NONE;
            transcribe_run(session, sil.data(), static_cast<int>(sil.size()), &rp);
        }
        auto dt  = ms_since(t0);
        last_run = Clock::now();
        has_run  = true;
        vlog("prewarm(T%d,%s%s) %lldms", target_T, ok ? "ane" : "full",
             (ok && double_wake) ? "x2" : "", dt);
    }

    std::string run_once(std::vector<float> pcm, const Config & c, int & infer_ms_out,
                         StageTimings * stg_out = nullptr, bool * aborted_out = nullptr) {
        if (aborted_out) *aborted_out = false;
        if (pcm.size() < 8000) pcm.resize(8000, 0.0f);
        std::vector<const char *> vptrs;
        vptrs.reserve(c.vocabulary.size());
        for (const auto & s : c.vocabulary) vptrs.push_back(s.c_str());
        struct transcribe_run_params rp;
        transcribe_run_params_init(&rp);
        rp.timestamps = TRANSCRIBE_TIMESTAMPS_NONE;
        if (!vptrs.empty()) { rp.vocabulary = vptrs.data(); rp.n_vocabulary = static_cast<int32_t>(vptrs.size()); }
        auto t0              = Clock::now();
        transcribe_status st = transcribe_run(session, pcm.data(), static_cast<int>(pcm.size()), &rp);
        infer_ms_out         = static_cast<int>(ms_since(t0));
        last_run             = Clock::now();
        has_run              = true;
        if (stg_out) {
            struct transcribe_timings tm;
            transcribe_timings_init(&tm);
            if (transcribe_get_timings(session, &tm) == TRANSCRIBE_OK) {
                *stg_out = {tm.mel_ms, tm.encode_ms, tm.decode_ms};
            }
        }
        if (st == TRANSCRIBE_ERR_ABORTED) {
            if (aborted_out) *aborted_out = true;
            return "";
        }
        if (st != TRANSCRIBE_OK) { vlog("transcribe_run failed (%d)", static_cast<int>(st)); return ""; }
        const char * txt = transcribe_full_text(session);
        return trim_ws(txt ? txt : "");
    }

    void loop() {
        while (true) {
            @autoreleasepool {
                DictationJob job;
                bool has_job = false, do_prewarm = false, do_live = false;
                int warm_T = 32;
                bool force_warm = false, double_wake = false;
                uint64_t live_sid = 0;
                size_t live_prev = 0, live_delta = 0;
                bool live_enabled = false;
                { std::lock_guard<std::mutex> clk(cfg_mu); live_enabled = cfg.live_transcript; }

                {
                    std::unique_lock<std::mutex> lk(mu);
                    if (!queue.empty()) {
                        job = std::move(queue.front());
                        queue.pop_front();
                        has_job = true;
                    } else if (stop) {
                        return;
                    } else if (recording_active) {
                        auto held_ms    = ms_since(recording_started);
                        auto since_last = has_run ? ms_since(last_run) : 999999LL;
                        if (held_ms > (live_enabled ? 60000 : 12000)) { recording_active = false; continue; }
                        if (held_ms < 320 && since_last >= 900) {
                            do_prewarm = true; warm_T = 32; force_warm = true; double_wake = (since_last >= 2000);
                        } else if (live_enabled && fetch_live_pcm) {
                            const bool is_long_clip = (last_live_samples > 177600 || held_ms > 11000);
                            const bool is_med_clip  = (!is_long_clip && (last_live_samples > 70400 || held_ms > 4300));
                            const long long period  = is_long_clip ? 550 : (is_med_clip ? 180 : 80);
                            const size_t min_delta  = is_long_clip ? 6400 : (is_med_clip ? 2880 : 1440);
                            auto since_live         = ms_since(last_live_at);
                            if (held_ms >= 240 && since_live >= period) {
                                do_live = true; live_sid = recording_sid; live_prev = last_live_samples; live_delta = min_delta;
                            } else if (!is_long_clip && since_last >= 900) {
                                do_prewarm = true; warm_T = prewarm_target_T(held_ms);
                            } else {
                                long long u = (held_ms < 240) ? (240 - held_ms) : std::max(16LL, period - since_live);
                                long long w = std::min(u, std::max(20LL, 920 - since_last));
                                cv.wait_for(lk, std::chrono::milliseconds(w),
                                            [&] { return stop || !queue.empty() || !recording_active; });
                                continue;
                            }
                        } else if (since_last >= 900) {
                            do_prewarm = true; warm_T = prewarm_target_T(held_ms);
                            force_warm = (held_ms < 400); double_wake = (held_ms < 400 && since_last >= 2000);
                        } else {
                            cv.wait_for(lk, std::chrono::milliseconds(std::max(50LL, 920 - since_last)),
                                        [&] { return stop || !queue.empty() || !recording_active; });
                            continue;
                        }
                    } else {
                        if (live_buf.capacity() > 16000 * 15) std::vector<float>().swap(live_buf);
                        cv.wait(lk, [&] { return stop || !queue.empty() || recording_active; });
                        continue;
                    }
                }

                if (do_prewarm) { prewarm_sync(warm_T, force_warm, double_wake); continue; }
                if (do_live) {
                    size_t snap_voice = 0;
                    bool ok = fetch_live_pcm(live_sid, live_prev, live_delta, live_buf, snap_voice);
                    { std::lock_guard<std::mutex> lk(mu); last_live_at = Clock::now(); }
                    if (!ok || live_buf.size() > 16000 * 60) continue;
                    Config c;
                    { std::lock_guard<std::mutex> lk(cfg_mu); c = cfg; }
                    size_t snap_n   = live_buf.size();
                    bool is_settled = (snap_voice > 0 && snap_n >= snap_voice + 1920);
                    if (live_hard_cancel.load(std::memory_order_acquire) ||
                        (live_commit_pending.load(std::memory_order_acquire) && !is_settled)) {
                        continue;
                    }
                    int live_ms      = 0;
                    bool live_aborted = false;
                    live_is_settled.store(is_settled, std::memory_order_release);
                    live_in_flight.store(true, std::memory_order_release);
                    std::string raw = run_once(live_buf, c, live_ms, nullptr, &live_aborted);
                    live_in_flight.store(false, std::memory_order_release);
                    if (live_aborted) {
                        vlog("[#%llu] live aborted for commit/cancel (%dms)",
                             static_cast<unsigned long long>(live_sid), live_ms);
                        continue;
                    }
                    std::string clean = postprocess_text(raw, c);
                    bool emit = false;
                    {
                        std::lock_guard<std::mutex> lk(mu);
                        if (recording_sid == live_sid || (!queue.empty() && queue.front().session_id == live_sid)) {
                            last_live_sid = live_sid; last_live_samples = snap_n; last_live_settled = is_settled;
                            last_live_at  = Clock::now(); last_live_raw = raw;
                            if (!clean.empty() && clean != last_live_text) {
                                last_live_text = clean;
                                emit           = recording_active && queue.empty();
                            }
                        }
                    }
                    if (emit && on_live_text) on_live_text(live_sid, std::move(clean));
                    continue;
                }
                if (has_job) {
                    Config c;
                    { std::lock_guard<std::mutex> lk(cfg_mu); c = cfg; }
                    int audio_ms = static_cast<int>((job.pcm.size() * 1000) / 16000);
                    int infer_ms = 0;
                    StageTimings stg{};
                    std::string raw, final;
                    bool reused = false;
                    {
                        std::lock_guard<std::mutex> lk(mu);
                        if (last_live_sid == job.session_id && last_live_settled && !last_live_text.empty() &&
                            job.last_voice_sample > 0 && job.last_voice_sample <= last_live_samples) {
                            raw = last_live_raw; final = last_live_text; reused = true;
                        }
                    }
                    if (!reused) {
                        raw   = run_once(std::move(job.pcm), c, infer_ms, &stg);
                        final = postprocess_text(raw, c);
                    }
                    if (live_buf.capacity() > 16000 * 15) std::vector<float>().swap(live_buf);
                    if (on_result) {
                        on_result(job.session_id, std::move(raw), std::move(final), std::move(job.front_app),
                                  audio_ms, job.stop_ms, infer_ms, stg, std::move(job.probe), job.released_at);
                    }
                }
            }
        }
    }
};

// ============================================================================
// Race-free 16 kHz Mono Float32 AudioQueue Recorder + Live RMS Level Meter
// ============================================================================

struct AudioRecorder {
    static constexpr int    kNumBuffers   = 6;
    static constexpr UInt32 kBufferFrames = 160;          // 10 ms per buffer
    static constexpr double kSampleRate   = 16000.0;
    static constexpr size_t kMaxSamples   = 16000 * 300;  // 5 min safety cap
    static constexpr int    kBands        = 9;

    std::mutex          dispose_mu;
    AudioQueueRef       queue = nullptr;
    AudioQueueBufferRef bufs[kNumBuffers]{};
    std::mutex          pcm_mu;
    std::vector<float>  pcm;
    std::atomic<bool>   active{false}, voice_dirty{false};
    std::atomic<size_t> last_voice_sample{0};
    std::atomic<float>  live_level{0.0f}, live_bands[kBands]{};
    uint64_t            active_sid = 0;

    static void callback(void * ud, AudioQueueRef q, AudioQueueBufferRef buf,
                         const AudioTimeStamp *, UInt32, const AudioStreamPacketDescription *) {
        auto * self = static_cast<AudioRecorder *>(ud);
        if (buf->mAudioDataByteSize > 0) {
            const auto * s = static_cast<const float *>(buf->mAudioData);
            size_t n = buf->mAudioDataByteSize / sizeof(float), chunk = std::max<size_t>(1, n / 5);
            double sum_sq = 0.0, diff_sq = 0.0;
            float sub[5]{};
            for (size_t i = 0; i < n; ++i) {
                double sq = static_cast<double>(s[i]) * s[i];
                sum_sq += sq;
                if (i > 0) { double d = static_cast<double>(s[i] - s[i - 1]); diff_sq += d * d; }
                sub[std::min<size_t>(4, i / chunk)] += static_cast<float>(sq);
            }
            float inv_n = n ? 1.0f / static_cast<float>(n) : 0.0f;
            float rms   = std::sqrt(static_cast<float>(sum_sq) * inv_n);
            float norm  = std::min(1.0f, std::pow(rms * 11.5f, 0.65f));
            float hnorm = std::min(1.0f, std::pow(std::sqrt(static_cast<float>(diff_sq) * inv_n) * 14.0f, 0.68f));
            self->live_level.store(norm, std::memory_order_relaxed);
            bool voiced = (rms > 0.003f);
            if (voiced) self->voice_dirty.store(true, std::memory_order_relaxed);

            float e[5];
            for (int k = 0; k < 5; ++k) e[k] = std::min(1.0f, std::pow(std::sqrt(sub[k] / chunk) * 12.0f, 0.65f));
            float b[kBands] = {
                0.35f * e[0] + 0.65f * hnorm, 0.55f * e[1] + 0.45f * hnorm, 0.70f * e[2] + 0.30f * norm,
                0.65f * e[3] + 0.35f * norm,  0.80f * norm + 0.20f * e[2],  0.65f * e[4] + 0.35f * norm,
                0.70f * e[1] + 0.30f * norm,  0.55f * e[3] + 0.45f * hnorm, 0.35f * e[4] + 0.65f * hnorm,
            };
            for (int k = 0; k < kBands; ++k) self->live_bands[k].store(std::min(1.0f, b[k]), std::memory_order_relaxed);

            std::lock_guard<std::mutex> lk(self->pcm_mu);
            if (self->pcm.size() + n <= kMaxSamples) {
                self->pcm.insert(self->pcm.end(), s, s + n);
                if (voiced) self->last_voice_sample.store(self->pcm.size(), std::memory_order_relaxed);
            }
        }
        if (self->active.load(std::memory_order_acquire)) AudioQueueEnqueueBuffer(q, buf, 0, nullptr);
    }

    bool start(const std::string & mic_uid, uint64_t sid) {
        std::lock_guard<std::mutex> dlk(dispose_mu);
        if (active.load()) return true;
        auto t0 = Clock::now();
        { std::lock_guard<std::mutex> lk(pcm_mu); pcm.clear(); pcm.reserve(160000); }
        live_level.store(0.0f, std::memory_order_relaxed);
        voice_dirty.store(false, std::memory_order_relaxed);
        last_voice_sample.store(0, std::memory_order_relaxed);
        for (int k = 0; k < kBands; ++k) live_bands[k].store(0.0f, std::memory_order_relaxed);

        AudioStreamBasicDescription fmt{kSampleRate, kAudioFormatLinearPCM,
                                        kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, 4, 1, 4, 1, 32, 0};
        if (OSStatus st = AudioQueueNewInput(&fmt, callback, this, nullptr, nullptr, 0, &queue); st != noErr || !queue) {
            vlog("[#%llu] AudioQueueNewInput failed (%d)", static_cast<unsigned long long>(sid), static_cast<int>(st));
            return false;
        }
        if (!mic_uid.empty()) {
            if (CFStringRef uid = CFStringCreateWithCString(nullptr, mic_uid.c_str(), kCFStringEncodingUTF8)) {
                if (OSStatus pst = AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
                    pst != noErr) {
                    vlog("[#%llu] mic_uid '%s' unavailable (%d), using default input",
                         static_cast<unsigned long long>(sid), mic_uid.c_str(), static_cast<int>(pst));
                }
                CFRelease(uid);
            }
        }
        for (int i = 0; i < kNumBuffers; ++i) {
            if (AudioQueueAllocateBuffer(queue, kBufferFrames * fmt.mBytesPerFrame, &bufs[i]) != noErr) {
                AudioQueueDispose(queue, true); queue = nullptr; return false;
            }
            AudioQueueEnqueueBuffer(queue, bufs[i], 0, nullptr);
        }
        active_sid = sid;
        active.store(true, std::memory_order_release);
        if (OSStatus st = AudioQueueStart(queue, nullptr); st != noErr) {
            active.store(false, std::memory_order_release);
            AudioQueueDispose(queue, true); queue = nullptr;
            vlog("[#%llu] AudioQueueStart failed (%d)", static_cast<unsigned long long>(sid), static_cast<int>(st));
            return false;
        }
        vlog("[#%llu] audio_start %lldms", static_cast<unsigned long long>(sid), ms_since(t0));
        return true;
    }

    bool snapshot_pcm(uint64_t sid, size_t last_snap, size_t min_delta,
                      std::vector<float> & out_pcm, size_t & out_voice_sample) {
        if (!active.load(std::memory_order_acquire)) return false;
        std::lock_guard<std::mutex> lk(pcm_mu);
        size_t vs = last_voice_sample.load(std::memory_order_relaxed);
        if (!active.load(std::memory_order_relaxed) || active_sid != sid || pcm.size() < 3840 || vs == 0) return false;
        bool settled_due = (last_snap < vs + 2400) && (pcm.size() >= vs + 1920);
        bool active_due  = voice_dirty.load(std::memory_order_relaxed) &&
                           (pcm.size() >= std::max<size_t>(3840, last_snap + min_delta));
        if (!active_due && !settled_due) return false;
        voice_dirty.store(false, std::memory_order_relaxed);
        out_voice_sample = vs;
        out_pcm.assign(pcm.begin(), pcm.end());
        return true;
    }

    std::vector<float> stop(uint64_t expected_sid, int * stop_ms_out = nullptr, size_t * last_voice_out = nullptr) {
        auto t0 = Clock::now();
        std::vector<float> out;
        if (last_voice_out) *last_voice_out = 0;
        if (!active.load(std::memory_order_acquire) || (expected_sid && active_sid != expected_sid)) return out;
        active.store(false, std::memory_order_release);
        live_level.store(0.0f, std::memory_order_relaxed);
        AudioQueueRef old_q = queue;
        queue = nullptr;
        if (old_q) AudioQueueStop(old_q, true);
        {
            std::lock_guard<std::mutex> lk(pcm_mu);
            out.swap(pcm);
            if (last_voice_out) *last_voice_out = last_voice_sample.load(std::memory_order_relaxed);
        }
        if (stop_ms_out) *stop_ms_out = static_cast<int>(ms_since(t0));
        if (old_q) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                std::lock_guard<std::mutex> dlk(this->dispose_mu);
                AudioQueueDispose(old_q, true);
            });
        }
        return out;
    }
};

// ============================================================================
// Focused Input Detection + Instant Paste / Clipboard Fallback + WAV Loader
// ============================================================================

NSString * to_ns(const std::string & s) {
    if (s.empty()) return @"";
    return [[NSString alloc] initWithBytes:s.data() length:s.size() encoding:NSUTF8StringEncoding] ?: @"";
}

const char * input_target_name(InputTarget t) {
    return t == InputTarget::NativeEditable ? "editable" : (t == InputTarget::NotEditable ? "clip_only" : "maybe+clip");
}

InputTarget detect_focused_target(std::string * app_name_out) {
    AXUIElementRef sys = AXUIElementCreateSystemWide();
    if (!sys) return InputTarget::MaybeEditable;
    AXUIElementSetMessagingTimeout(sys, 0.015f);

    if (app_name_out && app_name_out->empty()) {
        CFTypeRef app_ref = nullptr;
        if (AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute, &app_ref) == kAXErrorSuccess && app_ref) {
            pid_t pid = 0;
            if (AXUIElementGetPid(static_cast<AXUIElementRef>(app_ref), &pid) == kAXErrorSuccess && pid > 0) {
                NSRunningApplication * ra = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
                if (NSString * nm = ra.localizedName ?: ra.bundleIdentifier) *app_name_out = [nm UTF8String];
            }
            CFRelease(app_ref);
        }
    }

    CFTypeRef focused_ref = nullptr;
    AXError err = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute, &focused_ref);
    CFRelease(sys);
    if (err != kAXErrorSuccess || !focused_ref) return InputTarget::MaybeEditable;

    AXUIElementRef elem = static_cast<AXUIElementRef>(focused_ref);
    AXUIElementSetMessagingTimeout(elem, 0.015f);
    CFTypeRef role_ref = nullptr;
    NSString * role = nil;
    if (AXUIElementCopyAttributeValue(elem, kAXRoleAttribute, &role_ref) == kAXErrorSuccess && role_ref &&
        CFGetTypeID(role_ref) == CFStringGetTypeID()) {
        role = (__bridge NSString *) role_ref;
    }

    static NSSet<NSString *> * kEditRoles = [NSSet setWithArray:@[
        @"AXTextField", @"AXTextArea", @"AXComboBox", @"AXSearchField"]];
    static NSSet<NSString *> * kNonEditRoles = [NSSet setWithArray:@[
        @"AXButton", @"AXCheckBox", @"AXRadioButton", @"AXImage", @"AXStaticText", @"AXList", @"AXOutline",
        @"AXTable", @"AXRow", @"AXCell", @"AXBrowser", @"AXIcon", @"AXMenu", @"AXMenuItem", @"AXToolbar",
        @"AXSlider", @"AXTabGroup", @"AXFinderDesktop", @"AXSplitGroup"]];

    InputTarget result = InputTarget::MaybeEditable;
    if (role && [kEditRoles containsObject:role]) {
        result = InputTarget::NativeEditable;
    } else if (role && [kNonEditRoles containsObject:role]) {
        result = InputTarget::NotEditable;
    } else {
        Boolean vs = false, ss = false;
        bool settable = (AXUIElementIsAttributeSettable(elem, kAXValueAttribute, &vs) == kAXErrorSuccess && vs) ||
                        (AXUIElementIsAttributeSettable(elem, kAXSelectedTextAttribute, &ss) == kAXErrorSuccess && ss);
        result = settable ? InputTarget::NativeEditable : InputTarget::MaybeEditable;
    }
    if (role_ref) CFRelease(role_ref);
    CFRelease(focused_ref);
    return result;
}

void deliver_text_now(NSString * ns_text, InputTarget target) {
    if (!ns_text.length) return;
    NSPasteboard * pb   = [NSPasteboard generalPasteboard];
    NSString * prev_str = (target == InputTarget::NativeEditable) ? [pb stringForType:NSPasteboardTypeString] : nil;
    [pb clearContents];
    [pb setString:ns_text forType:NSPasteboardTypeString];
    if (target == InputTarget::NativeEditable) {
        [pb setData:[NSData data] forType:@"org.nspasteboard.TransientType"];
        [pb setData:[NSData data] forType:@"org.nspasteboard.AutoGeneratedType"];
    }
    NSInteger our_change = [pb changeCount];
    if (target == InputTarget::NotEditable) return;

    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStatePrivate);
    for (bool down : {true, false}) {
        CGEventRef ev = CGEventCreateKeyboardEvent(src, 9, down);  // Cmd+V
        CGEventSetFlags(ev, kCGEventFlagMaskCommand);
        CGEventSetIntegerValueField(ev, kCGEventSourceUserData, kSyntheticEventTag);
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
    if (src) CFRelease(src);

    if (prev_str) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            NSPasteboard * pb2 = [NSPasteboard generalPasteboard];
            if ([pb2 changeCount] == our_change) {
                [pb2 clearContents];
                [pb2 setString:prev_str forType:NSPasteboardTypeString];
            }
        });
    }
}

void play_blip(bool start_sound, bool enabled, float volume) {
    if (!enabled) return;
    if (NSSound * s = [NSSound soundNamed:start_sound ? @"Tink" : @"Pop"]) {
        [s stop]; s.volume = volume; [s play];
    }
}

bool load_wav_16k(const std::string & path, std::vector<float> & out) {
    std::ifstream f(path, std::ios::binary);
    if (!f) return false;
    std::vector<uint8_t> d((std::istreambuf_iterator<char>(f)), {});
    if (d.size() < 44 || std::memcmp(d.data(), "RIFF", 4) != 0) return false;
    auto u16 = [&](size_t o) { return static_cast<uint16_t>(d[o] | (d[o + 1] << 8)); };
    auto u32 = [&](size_t o) { return uint32_t(d[o]) | (uint32_t(d[o+1])<<8) | (uint32_t(d[o+2])<<16) | (uint32_t(d[o+3])<<24); };
    uint16_t fmt = 0, ch = 0, bits = 0;
    uint32_t sr = 0;
    const uint8_t * pcm = nullptr;
    size_t pcm_sz = 0;
    for (size_t off = 12; off + 8 <= d.size();) {
        uint32_t sz = std::min<uint32_t>(u32(off + 4), static_cast<uint32_t>(d.size() - (off + 8)));
        size_t pay = off + 8;
        if (std::memcmp(d.data() + off, "fmt ", 4) == 0 && sz >= 16) {
            fmt = u16(pay); ch = u16(pay + 2); sr = u32(pay + 4); bits = u16(pay + 14);
        } else if (std::memcmp(d.data() + off, "data", 4) == 0) {
            pcm = d.data() + pay; pcm_sz = sz; break;
        }
        off = pay + sz + (sz & 1);
    }
    if (!pcm || !ch || !sr || !bits) return false;
    size_t bps = bits / 8, frames = pcm_sz / (bps * ch);
    out.resize(frames);
    for (size_t i = 0; i < frames; ++i) {
        float acc = 0.0f;
        for (uint16_t c = 0; c < ch; ++c) {
            const uint8_t * p = pcm + (i * ch + c) * bps;
            if (fmt == 3 && bits == 32) { float v; std::memcpy(&v, p, 4); acc += v; }
            else if (fmt == 1 && bits == 16) acc += static_cast<int16_t>(p[0] | (p[1] << 8)) / 32768.0f;
        }
        out[i] = acc / ch;
    }
    return true;
}

}  // namespace

// ============================================================================
// Pure Monochrome Black-and-White Spring-Physics 9-Band Animated HUD
// ============================================================================

enum class HudMode { Hidden, Recording, Processing, Copied, Closing };

@interface VoxHudView : NSView {
@public
    float _barPos[9], _barVel[9], _scale, _scaleVel, _opacity, _rimFlash, _aura, _phase, _checkProg;
    float _pillW, _pillWVel, _pillH, _pillHVel, _textAlpha, _textPulse, _scrollY, _scrollVel;
    CGFloat _measuredTextH, _peakTextH;
    NSString * _liveText;
    NSFont * _liveFont, * _copiedFont;
    CTParagraphStyleRef _ctPara;
    HudMode _mode;
    BOOL _locked;
}
- (void)beginEnterLocked:(BOOL)locked;
- (void)beginCopied;
- (void)beginClose;
- (void)setLiveText:(NSString *)text;
- (BOOL)tickWithBands:(const float *)bands level:(float)level mode:(HudMode)mode locked:(BOOL)locked dt:(float)dt;
@end

@implementation VoxHudView

static constexpr CGFloat kPanelW = 600, kPanelH = 280, kPillBottomY = 18;
static constexpr CGFloat kCompactPillW = 116, kCompactPillH = 34, kLivePillW = 540;
static constexpr CGFloat kTextPadX = 22, kTextPadTop = 16, kTextPadBot = 12, kFooterWaveH = 34, kMaxTextVpH = 152;

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.wantsLayer = YES;
    _scale = 0.72f; _pillW = kCompactPillW; _pillH = kCompactPillH;
    _liveText = @"";
    _liveFont = [NSFont systemFontOfSize:15.0 weight:NSFontWeightMedium];
    _copiedFont = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    CTLineBreakMode lb = kCTLineBreakByWordWrapping;
    CGFloat ls = 4.0;
    CTParagraphStyleSetting ps[2] = {
        {kCTParagraphStyleSpecifierLineBreakMode, sizeof(lb), &lb},
        {kCTParagraphStyleSpecifierLineSpacingAdjustment, sizeof(ls), &ls},
    };
    _ctPara = CTParagraphStyleCreate(ps, 2);
    _mode = HudMode::Hidden;
    for (int i = 0; i < 9; ++i) _barPos[i] = 0.14f;
    return self;
}

- (void)dealloc { if (_ctPara) { CFRelease(_ctPara); _ctPara = nullptr; } }
- (BOOL)isOpaque { return NO; }

- (void)resetTextState {
    _liveText = @""; _measuredTextH = _peakTextH = 0; _textAlpha = _textPulse = _scrollY = _scrollVel = 0;
}

- (void)beginEnterLocked:(BOOL)locked {
    _locked = locked;
    [self resetTextState];
    _pillW = kCompactPillW; _pillWVel = 0; _pillH = kCompactPillH; _pillHVel = 0;
    if (_mode == HudMode::Hidden || _mode == HudMode::Closing || _mode == HudMode::Copied) {
        _scale = 0.76f; _scaleVel = 4.0f; _opacity = 0; _rimFlash = 1.0f;
        for (int i = 0; i < 9; ++i) { _barPos[i] = 0.12f; _barVel[i] = 1.8f + 0.5f * std::sin(i * 0.9f); }
    } else {
        _rimFlash = 0.75f;
    }
    _mode = HudMode::Recording; _checkProg = 0;
}

- (void)beginCopied {
    _mode = HudMode::Copied;
    [self resetTextState];
    _checkProg = 0; _rimFlash = 1.0f; _scaleVel += 2.2f;
}

- (void)beginClose { if (_mode != HudMode::Hidden) _mode = HudMode::Closing; }

- (void)setLiveText:(NSString *)text {
    NSString * next = text ?: @"";
    if ([next isEqualToString:_liveText]) return;
    _liveText = [next copy];
    if (_liveText.length > 0) {
        NSDictionary * attrs = @{
            (__bridge id) kCTFontAttributeName : _liveFont,
            (__bridge id) kCTParagraphStyleAttributeName : (__bridge id) _ctPara,
        };
        NSAttributedString * as = [[NSAttributedString alloc] initWithString:_liveText attributes:attrs];
        CTFramesetterRef fs = CTFramesetterCreateWithAttributedString((__bridge CFAttributedStringRef) as);
        CGSize fit = CTFramesetterSuggestFrameSizeWithConstraints(
            fs, CFRangeMake(0, 0), nullptr, CGSizeMake(kLivePillW - kTextPadX * 2, 4000), nullptr);
        CFRelease(fs);
        _measuredTextH = std::max<CGFloat>(22.0, std::ceil(fit.height) + 4.0);
        _peakTextH = std::max(_peakTextH, _measuredTextH);
        _textPulse = 1.0f;
    } else {
        _measuredTextH = _peakTextH = 0;
    }
}

- (BOOL)tickWithBands:(const float *)bands level:(float)level mode:(HudMode)mode locked:(BOOL)locked dt:(float)dt {
    dt = std::clamp(dt, 1.0f / 240.0f, 1.0f / 30.0f);
    _mode = mode; _locked = locked;
    _phase += ((mode == HudMode::Processing) ? 21.6f : 9.0f) * dt;
    auto spring = [dt](float & x, float & v, float target, float k, float c, float lo, float hi) {
        v += ((target - x) * k - v * c) * dt;
        x = std::clamp(x + v * dt, lo, hi);
    };
    auto exp_lerp = [dt](float cur, float target, float rate) { return cur + (target - cur) * (1.0f - std::exp(-rate * dt)); };

    const bool hasLive = (_liveText.length > 0) && (mode != HudMode::Copied);
    float targetW = hasLive ? kLivePillW : kCompactPillW;
    float targetH = hasLive ? float(kFooterWaveH + kTextPadBot + std::min(_peakTextH, kMaxTextVpH) + kTextPadTop) : kCompactPillH;
    spring(_pillW, _pillWVel, targetW, 324, 36, kCompactPillW, kLivePillW);
    spring(_pillH, _pillHVel, targetH, 324, 36, kCompactPillH, float(kFooterWaveH + kTextPadBot + kMaxTextVpH + kTextPadTop));
    spring(_scrollY, _scrollVel, hasLive ? float(std::max<CGFloat>(0, _measuredTextH - kMaxTextVpH)) : 0.0f, 256, 32, 0, 1e6f);

    bool closing = (mode == HudMode::Closing);
    spring(_scale, _scaleVel, closing ? 0.90f : 1.0f, closing ? 280 : 360, closing ? 30 : 38, 0.55f, 1.05f);
    if (!closing && std::fabs(_scale - 1.0f) < 0.001f && std::fabs(_scaleVel) < 0.01f) { _scale = 1; _scaleVel = 0; }

    _opacity   = exp_lerp(_opacity, closing ? 0.0f : 1.0f, closing ? 20.0f : 25.0f);
    _rimFlash *= std::exp(-7.6f * dt);
    _textPulse *= std::exp(-9.0f * dt);
    _textAlpha = exp_lerp(_textAlpha, hasLive ? 1.0f : 0.0f, 18.0f);
    _aura      = exp_lerp(_aura, mode == HudMode::Recording ? level : (mode == HudMode::Processing ? 0.55f : 0.35f), 15.0f);
    if (mode == HudMode::Copied) _checkProg = std::min(1.0f, _checkProg + dt * 5.8f);

    static constexpr float kEnv[9] = {0.36f, 0.58f, 0.80f, 0.94f, 1.00f, 0.94f, 0.80f, 0.58f, 0.36f};
    for (int i = 0; i < 9; ++i) {
        float t = 0.10f;
        if (mode == HudMode::Processing) {
            t = 0.18f + 0.78f * (0.5f + 0.5f * std::sin(_phase * 1.35f - std::fabs(i - 4.0f) * 0.95f)) * kEnv[i];
        } else if (mode == HudMode::Recording) {
            float br = 0.12f + 0.055f * (0.5f + 0.5f * std::sin(_phase + i * 0.75f));
            float fl = 0.84f + 0.16f * std::sin(_phase * 2.2f + i * 1.7f);
            t = std::min(1.0f, br + (bands ? bands[i] : level) * 0.92f * kEnv[i] * fl);
        }
        bool up = t > _barPos[i];
        spring(_barPos[i], _barVel[i], t, up ? 420 : 190, up ? 20 : 16, 0.08f, 1.05f);
    }
    [self setNeedsDisplay:YES];
    return !(closing && _opacity < 0.015f);
}

- (void)drawWaveformIn:(CGContextRef)ctx cx:(CGFloat)cx cy:(CGFloat)cy pillX:(CGFloat)pillX live:(BOOL)live {
    CGFloat barW = live ? 2.3 : 2.6, gap = live ? 4.0 : 4.6;
    CGFloat maxH = (live ? kFooterWaveH - 12.0 : kCompactPillH - 11.0);
    CGFloat startX = cx - (9 * barW + 8 * gap) * 0.5;
    for (int i = 0; i < 9; ++i) {
        float v = std::clamp(_barPos[i], live ? 0.10f : 0.08f, 1.0f);
        CGFloat h = std::max<CGFloat>(live ? 2.8 : 3.0, maxH * v);
        CGPathRef p = CGPathCreateWithRoundedRect(CGRectMake(startX + i * (barW + gap), cy - h * 0.5, barW, h),
                                                  barW * 0.5, barW * 0.5, nullptr);
        if (v > (live ? 0.50f : 0.45f)) {
            CGContextSaveGState(ctx);
            CGColorRef bc = CGColorCreateGenericRGB(1, 1, 1, (live ? 0.36 : 0.42) * v);
            CGContextSetShadowWithColor(ctx, CGSizeZero, (live ? 3.8 : 4.5) * v, bc);
            CGColorRelease(bc);
            CGContextAddPath(ctx, p);
            CGContextSetRGBFillColor(ctx, 1, 1, 1, (live ? 0.65 : 0.62) + (live ? 0.35 : 0.38) * v);
            CGContextFillPath(ctx);
            CGContextRestoreGState(ctx);
        } else {
            CGContextAddPath(ctx, p);
            CGContextSetRGBFillColor(ctx, 1, 1, 1, (live ? 0.54 : 0.56) + (live ? 0.46 : 0.44) * v);
            CGContextFillPath(ctx);
        }
        CGPathRelease(p);
    }
    if (_locked) {
        CGContextSetRGBFillColor(ctx, 1, 1, 1, (live ? 0.58 : 0.60) + (live ? 0.42 : 0.40) * std::sin(_phase * 1.4f));
        CGContextFillEllipseInRect(ctx, CGRectMake(pillX + (live ? 14.0 : 11.0), cy - 2.0, 4.0, 4.0));
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    (void) dirtyRect;
    if (_opacity <= 0.005f) return;
    CGContextRef ctx = [[NSGraphicsContext currentContext] CGContext];
    CGFloat cx = self.bounds.size.width * 0.5, compactCy = kPillBottomY + kCompactPillH * 0.5;
    CGFloat snapW = std::round(_pillW * 2.0) * 0.5, snapH = std::round(_pillH * 2.0) * 0.5;
    CGRect pill = CGRectMake(std::round((cx - snapW * 0.5) * 2.0) * 0.5, kPillBottomY, snapW, snapH);
    CGFloat radius = std::min<CGFloat>(16.0, snapH * 0.5);
    CGPathRef pillPath = CGPathCreateWithRoundedRect(pill, radius, radius, nullptr);

    CGContextSaveGState(ctx);
    CGContextSetAlpha(ctx, _opacity);
    CGContextTranslateCTM(ctx, cx, compactCy + (1.0f - _opacity) * -6.0f);
    CGContextScaleCTM(ctx, _scale, _scale);
    CGContextTranslateCTM(ctx, -cx, -compactCy);

    // Pure-black drop shadow + matte fill
    CGContextSaveGState(ctx);
    CGColorRef sc = CGColorCreateGenericRGB(0, 0, 0, 0.58);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, -4.0), 12.0, sc);
    CGColorRelease(sc);
    CGContextAddPath(ctx, pillPath);
    CGContextSetRGBFillColor(ctx, 0.04, 0.04, 0.04, 0.96);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);

    // Interior sheen, radial glow, waveform & transcript
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, pillPath);
    CGContextClip(ctx);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat locs[2] = {0, 1}, sheenC[8] = {1, 1, 1, 0.065, 1, 1, 1, 0};
    CGGradientRef sheen = CGGradientCreateWithColorComponents(cs, sheenC, locs, 2);
    CGContextDrawLinearGradient(ctx, sheen, CGPointMake(cx, CGRectGetMaxY(pill)),
                                CGPointMake(cx, CGRectGetMaxY(pill) - std::min<CGFloat>(28.0, snapH * 0.5)), 0);
    CGGradientRelease(sheen);

    bool showLive = (_textAlpha > 0.04f && _liveText.length > 0 && _mode != HudMode::Copied);
    CGFloat morph = showLive ? std::clamp<CGFloat>((snapH - kCompactPillH) / 26.0, 0, 1) : 0;
    CGFloat waveCy = showLive ? (kPillBottomY + kFooterWaveH * 0.5) : compactCy;
    CGFloat glowC[8] = {1, 1, 1, 0.03 + 0.06 * _aura, 1, 1, 1, 0};
    CGGradientRef glow = CGGradientCreateWithColorComponents(cs, glowC, locs, 2);
    CGContextDrawRadialGradient(ctx, glow, CGPointMake(cx, waveCy), 0, CGPointMake(cx, waveCy), 18 + 8 * _aura, 0);
    CGGradientRelease(glow);

    if (_mode == HudMode::Copied) {
        CGFloat p1 = std::min(1.0f, _checkProg * 2.2f), p2 = std::clamp((_checkProg - 0.42f) * 2.0f, 0.0f, 1.0f);
        CGPoint a{cx - 28, compactCy - 0.5}, m{cx - 24.5, compactCy - 4.0}, e{cx - 18, compactCy + 3.5};
        CGContextSetRGBStrokeColor(ctx, 1, 1, 1, 0.96);
        CGContextSetLineWidth(ctx, 1.9);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, a.x, a.y);
        CGContextAddLineToPoint(ctx, a.x + (m.x - a.x) * p1, a.y + (m.y - a.y) * p1);
        if (p2 > 0) CGContextAddLineToPoint(ctx, m.x + (e.x - m.x) * p2, m.y + (e.y - m.y) * p2);
        CGContextStrokePath(ctx);
        [@"copied" drawAtPoint:NSMakePoint(cx - 11.0, compactCy - 7.0) withAttributes:@{
            NSFontAttributeName : _copiedFont,
            NSForegroundColorAttributeName : [NSColor colorWithWhite:1.0 alpha:0.92 * _checkProg],
        }];
    } else if (showLive) {
        [self drawWaveformIn:ctx cx:cx cy:waveCy pillX:pill.origin.x live:YES];
        CGFloat textVis = _textAlpha * morph, divY = kPillBottomY + kFooterWaveH;
        CGContextSetRGBFillColor(ctx, 1, 1, 1, 0.09 * textVis);
        CGContextFillRect(ctx, CGRectMake(pill.origin.x + 14, divY, snapW - 28, 1));
        CGFloat fixedW = kLivePillW - kTextPadX * 2, vpY = divY + kTextPadBot;
        CGFloat vpH = std::max<CGFloat>(1, CGRectGetMaxY(pill) - kTextPadTop - vpY);
        CGRect textVp = CGRectMake(pill.origin.x + kTextPadX, vpY, std::max<CGFloat>(1, snapW - kTextPadX * 2), vpH);
        if (textVis > 0.02 && vpH > 10) {
            CGContextSaveGState(ctx);
            CGContextClipToRect(ctx, textVp);
            CGColorRef wc = CGColorCreateGenericRGB(1, 1, 1, 0.96 * textVis);
            NSAttributedString * as = [[NSAttributedString alloc] initWithString:_liveText attributes:@{
                (__bridge id) kCTFontAttributeName : _liveFont,
                (__bridge id) kCTForegroundColorAttributeName : (__bridge id) wc,
                (__bridge id) kCTParagraphStyleAttributeName : (__bridge id) _ctPara,
            }];
            CTFramesetterRef fs = CTFramesetterCreateWithAttributedString((__bridge CFAttributedStringRef) as);
            CGFloat frameH = std::max<CGFloat>(vpH, _measuredTextH + 8);
            CGPathRef tp = CGPathCreateWithRect(CGRectMake(cx - fixedW * 0.5, vpY + vpH + _scrollY - frameH, fixedW, frameH), nullptr);
            CTFrameRef cf = CTFramesetterCreateFrame(fs, CFRangeMake(0, 0), tp, nullptr);
            CGContextSetTextMatrix(ctx, CGAffineTransformIdentity);
            CTFrameDraw(cf, ctx);
            CFRelease(cf); CGPathRelease(tp); CFRelease(fs); CGColorRelease(wc);
            if (_scrollY > 2.0f) {
                CGFloat fC[8] = {0.04, 0.04, 0.04, std::min<CGFloat>(0.96, _scrollY / 14.0), 0.04, 0.04, 0.04, 0};
                CGGradientRef fade = CGGradientCreateWithColorComponents(cs, fC, locs, 2);
                CGContextDrawLinearGradient(ctx, fade, CGPointMake(cx, CGRectGetMaxY(textVp)),
                                            CGPointMake(cx, CGRectGetMaxY(textVp) - std::min<CGFloat>(22, vpH * 0.3)), 0);
                CGGradientRelease(fade);
            }
            CGContextRestoreGState(ctx);
        }
    } else {
        [self drawWaveformIn:ctx cx:cx cy:compactCy pillX:pill.origin.x live:NO];
    }
    CGColorSpaceRelease(cs);
    CGContextRestoreGState(ctx);

    CGPathRef rimPath = CGPathCreateWithRoundedRect(CGRectInset(pill, 0.5, 0.5), std::max<CGFloat>(0, radius - 0.5),
                                                    std::max<CGFloat>(0, radius - 0.5), nullptr);
    CGContextAddPath(ctx, rimPath);
    CGContextSetRGBStrokeColor(ctx, 1, 1, 1, _locked ? 0.24 : 0.16);
    CGContextSetLineWidth(ctx, 1.0);
    CGContextStrokePath(ctx);
    CGPathRelease(rimPath);
    CGPathRelease(pillPath);
    CGContextRestoreGState(ctx);
}

@end

// ============================================================================
// Native AppKit Controller (Menu Bar + Lazy Monochrome HUD + CGEventTap)
// ============================================================================

@interface VoxController : NSObject <NSApplicationDelegate> {
@public
    VoxEngine        _engine;
    AudioRecorder    _recorder;
    Config           _cfg;
    dispatch_queue_t _audioQueue;

    NSStatusItem *  _statusItem;
    NSPanel *       _hudPanel;
    VoxHudView *    _hudView;
    CADisplayLink * _hudLink;
    CFTimeInterval  _hudLastTs;
    HudMode         _hudMode;
    BOOL            _hudLocked;
    uint64_t        _copiedToken, _reliefToken;

    CFMachPortRef      _eventTap;
    CFRunLoopSourceRef _tapSource;
    NSTimer *          _permTimer;

    bool _fnDown, _recording, _locked, _hasLastTap;
    uint64_t _sessionId;
    Clock::time_point _recStarted, _lastTapUp;
    std::vector<std::string> _recent;
    int _lastTotalMs, _lastInferMs;
    id<NSObject> _latencyActivity;
}
- (void)rebuildMenu;
- (void)beginSessionLocked:(BOOL)locked;
- (void)endSessionCommit:(BOOL)commit reason:(const char *)reason;
- (void)pasteLast;
- (void)showHudProcessing:(BOOL)processing locked:(BOOL)locked;
- (void)showHudCopied;
- (void)hideHud;
@end

static CGEventRef event_tap_cb(CGEventTapProxy, CGEventType type, CGEventRef event, void * refcon) {
    VoxController * self = (__bridge VoxController *) refcon;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        vlog("tap_reenable (type=%u)", static_cast<unsigned>(type));
        if (self->_eventTap) CGEventTapEnable(self->_eventTap, true);
        if (!self->_recording) self->_fnDown = false;
        return event;
    }
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == kSyntheticEventTag) return event;

    CGEventFlags flags = CGEventGetFlags(event);
    constexpr CGEventFlags kOtherMods =
        kCGEventFlagMaskCommand | kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskShift;

    if (type == kCGEventKeyDown) {
        int64_t kc = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        if (kc == 9 && (flags & kCGEventFlagMaskAlternate) && (flags & kCGEventFlagMaskShift) &&
            !(flags & (kCGEventFlagMaskCommand | kCGEventFlagMaskControl))) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self pasteLast]; });
            return nullptr;
        }
        if (kc == 53 && self->_recording) { [self endSessionCommit:NO reason:"esc"]; return nullptr; }
        if (self->_recording && !self->_locked && ms_since(self->_recStarted) < 300) {
            [self endSessionCommit:NO reason:"fn_chord_key"];
        }
        return event;
    }

    if (type == kCGEventFlagsChanged) {
        int64_t kc   = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        bool is_fn   = (kc == 63 || kc == 179);
        bool fn_now  = (flags & kCGEventFlagMaskSecondaryFn) != 0;
        bool mod     = (flags & kOtherMods) != 0;

        if (is_fn && fn_now && !self->_fnDown) {
            self->_fnDown = true;
            if (mod) return event;
            if (self->_recording && self->_locked) { [self endSessionCommit:YES reason:"unlock_tap"]; return event; }
            bool dbl = self->_cfg.double_tap_lock && self->_hasLastTap && ms_since(self->_lastTapUp) < 350;
            self->_hasLastTap = false;
            [self beginSessionLocked:dbl];
        } else if (!fn_now && (self->_fnDown || (self->_recording && !self->_locked))) {
            self->_fnDown = false;
            if (self->_recording && !self->_locked) {
                if (ms_since(self->_recStarted) < 160 && self->_cfg.double_tap_lock) {
                    self->_lastTapUp = Clock::now(); self->_hasLastTap = true;
                    [self endSessionCommit:NO reason:"short_tap"];
                } else {
                    [self endSessionCommit:YES reason:"fn_up"];
                }
            }
        } else if (fn_now && mod && self->_recording && !self->_locked && ms_since(self->_recStarted) < 300) {
            [self endSessionCommit:NO reason:"fn_chord_mod"];
        }
    }
    return event;
}

@implementation VoxController

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void) note;
    setvbuf(stderr, nullptr, _IOLBF, 0);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    _audioQueue = dispatch_queue_create("com.local.vox.audio",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));

    _cfg     = load_config();
    _recent  = load_recent_history(8);
    _hudMode = HudMode::Hidden;
    if (_cfg.show_menu_bar) [self setupStatusItem];

    __weak VoxController * weakSelf = self;
    _engine.fetch_live_pcm = [weakSelf](uint64_t sid, size_t prev, size_t delta, std::vector<float> & out, size_t & vs) {
        VoxController * s = weakSelf;
        return s ? s->_recorder.snapshot_pcm(sid, prev, delta, out, vs) : false;
    };
    _engine.on_live_text = [weakSelf](uint64_t sid, std::string text) {
        NSString * nsLive = to_ns(text);
        dispatch_async(dispatch_get_main_queue(), ^{
            VoxController * s = weakSelf;
            if (s && s->_recording && s->_sessionId == sid && s->_cfg.live_transcript) [s->_hudView setLiveText:nsLive];
        });
    };
    _engine.on_result = [weakSelf](uint64_t sid, std::string raw, std::string text, std::string app, int audio_ms,
                                   int stop_ms, int infer_ms, StageTimings stg, std::shared_ptr<TargetProbe> probe,
                                   Clock::time_point released_at) {
        NSString * nsRaw = to_ns(raw), * nsText = to_ns(text), * nsApp = to_ns(app);
        dispatch_async(dispatch_get_main_queue(), ^{
            VoxController * s = weakSelf;
            if (!s) return;
            if (!nsText.length) {
                if (!s->_recording) [s hideHud];
                vlog("[#%llu] empty transcript (audio=%.2fs infer=%dms mel=%.1f enc=%.1f dec=%.1f)",
                     static_cast<unsigned long long>(sid), audio_ms / 1000.0, infer_ms, stg.mel_ms, stg.encode_ms, stg.decode_ms);
                [s scheduleIdlePressureRelief];
                return;
            }
            std::string app_str = nsApp.length ? [nsApp UTF8String] : "";
            int ax_ms = 0;
            InputTarget target = probe ? probe->wait(app_str, ax_ms) : detect_focused_target(&app_str);
            auto p0 = Clock::now();
            deliver_text_now(nsText, target);
            int paste_ms = static_cast<int>(ms_since(p0)), total_ms = static_cast<int>(ms_since(released_at));

            if (!s->_recording) {
                if (target == InputTarget::NotEditable) [s showHudCopied];
                else { if (s->_cfg.live_transcript) [s->_hudView setLiveText:nsText]; [s hideHud]; }
            }
            std::string raw_str = [nsRaw UTF8String], text_str = [nsText UTF8String];
            vlog("[#%llu] done audio=%.2fs stop=%dms infer=%dms(mel=%.1f enc=%.1f dec=%.1f) ax=%dms paste=%dms total=%dms target=%s app=\"%s\"",
                 static_cast<unsigned long long>(sid), audio_ms / 1000.0, stop_ms, infer_ms,
                 stg.mel_ms, stg.encode_ms, stg.decode_ms, ax_ms, paste_ms, total_ms,
                 input_target_name(target), app_str.c_str());

            s->_lastInferMs = infer_ms; s->_lastTotalMs = total_ms;
            s->_recent.insert(s->_recent.begin(), text_str);
            if (s->_recent.size() > 8) s->_recent.resize(8);
            [s rebuildMenu];
            append_history_async(std::move(app_str), std::move(raw_str), std::move(text_str), audio_ms, infer_ms, total_ms);
            [s scheduleIdlePressureRelief];
        });
    };

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        if (!self->_engine.load(self->_cfg)) {
            dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
            return;
        }
        self->_engine.start_worker();
        dispatch_async(dispatch_get_main_queue(), ^{ [self setIconActive:NO ready:YES]; [self rebuildMenu]; });
    });

    [self ensurePermissionsAndTap];
    auto * nc = [[NSWorkspace sharedWorkspace] notificationCenter];
    [nc addObserver:self selector:@selector(handleSystemWake:) name:NSWorkspaceDidWakeNotification object:nil];
    [nc addObserver:self selector:@selector(handleActiveSpaceChange:) name:NSWorkspaceActiveSpaceDidChangeNotification object:nil];
}

// Reclaim freed libmalloc pages while idle (0 ms impact on dictation critical path)
- (void)scheduleIdlePressureRelief {
    uint64_t tok = ++_reliefToken;
    __weak VoxController * weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        VoxController * s = weakSelf;
        if (s && s->_reliefToken == tok && !s->_recording && s->_hudMode == HudMode::Hidden) {
            malloc_zone_pressure_relief(nullptr, 0);
        }
    });
}

- (void)handleSystemWake:(NSNotification *)note {
    (void) note;
    vlog("system_wake: resetting fn state and re-enabling event tap");
    _fnDown = false;
    if (_recording) [self endSessionCommit:NO reason:"system_wake"];
    if (_eventTap) CGEventTapEnable(_eventTap, true);
}

- (void)handleActiveSpaceChange:(NSNotification *)note {
    (void) note;
    if (_hudMode != HudMode::Hidden && _hudPanel && !_hudPanel.onActiveSpace) {
        [self presentHudPanelOnActiveSpace];
        [self ensureHudTimerRunning];
    }
}

- (void)applicationWillTerminate:(NSNotification *)note {
    (void) note;
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self];
    [_permTimer invalidate]; _permTimer = nil;
    [_hudLink invalidate];   _hudLink   = nil;
    if (_eventTap) {
        CGEventTapEnable(_eventTap, false);
        if (_tapSource) { CFRunLoopRemoveSource(CFRunLoopGetMain(), _tapSource, kCFRunLoopCommonModes); CFRelease(_tapSource); _tapSource = nullptr; }
        CFRelease(_eventTap); _eventTap = nullptr;
    }
    dispatch_sync(_audioQueue, ^{ (void) self->_recorder.stop(0); });
    _engine.shutdown();
}

- (void)setupStatusItem {
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    [self setIconActive:NO ready:NO];
    [self rebuildMenu];
}

- (void)setIconActive:(BOOL)active ready:(BOOL)ready {
    if (!_statusItem) return;
    NSString * sym = active ? @"waveform.circle.fill" : (ready ? @"waveform" : @"ellipsis.circle");
    NSImage * img  = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:@"Vox"];
    if (img) { [img setTemplate:YES]; _statusItem.button.image = img; _statusItem.button.title = @""; }
    else     { _statusItem.button.title = active ? @"●" : @"V"; }
}

- (NSPanel *)createHudPanelWithFrame:(NSRect)frame {
    NSPanel * p = [[NSPanel alloc] initWithContentRect:frame
                                             styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                               backing:NSBackingStoreBuffered defer:YES];
    p.opaque = NO; p.backgroundColor = [NSColor clearColor]; p.hasShadow = NO; p.ignoresMouseEvents = YES;
    p.alphaValue = 1.0; p.hidesOnDeactivate = NO; p.floatingPanel = YES; p.level = NSScreenSaverWindowLevel;
    p.worksWhenModal = YES; p.becomesKeyOnlyIfNeeded = YES; p.canBecomeVisibleWithoutLogin = YES;
    p.releasedWhenClosed = NO;
    p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary |
                           NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle |
                           NSWindowCollectionBehaviorCanJoinAllApplications;
    return p;
}

- (void)ensureHudView {
    if (!_hudView) _hudView = [[VoxHudView alloc] initWithFrame:NSMakeRect(0, 0, kPanelW, kPanelH)];
}

- (void)destroyHudPanel {
    if (_hudPanel) { _hudPanel.contentView = nil; [_hudPanel orderOut:nil]; [_hudPanel close]; _hudPanel = nil; }
}

- (void)positionHudOnActiveScreen {
    NSPoint mouse = [NSEvent mouseLocation];
    NSScreen * scr = nil;
    for (NSScreen * s in [NSScreen screens]) {
        if (NSPointInRect(mouse, s.frame)) { scr = s; break; }
    }
    if (!scr) scr = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
    if (scr && _hudPanel) {
        NSRect vf = scr.visibleFrame;
        [_hudPanel setFrameOrigin:NSMakePoint(vf.origin.x + (vf.size.width - kPanelW) * 0.5, vf.origin.y + 8.0)];
    }
}

- (void)presentHudPanelOnActiveSpace {
    [self ensureHudView];
    if (!_hudPanel || !_hudPanel.onActiveSpace) {
        [self destroyHudPanel];
        _hudView.frame = NSMakeRect(0, 0, kPanelW, kPanelH);
        _hudPanel = [self createHudPanelWithFrame:NSMakeRect(0, 0, kPanelW, kPanelH)];
        _hudPanel.contentView = _hudView;
    }
    [self positionHudOnActiveScreen];
    [_hudPanel orderFrontRegardless];
    if (!_hudPanel.onActiveSpace) {
        [self destroyHudPanel];
        _hudView.frame = NSMakeRect(0, 0, kPanelW, kPanelH);
        _hudPanel = [self createHudPanelWithFrame:NSMakeRect(0, 0, kPanelW, kPanelH)];
        _hudPanel.contentView = _hudView;
        [self positionHudOnActiveScreen];
        [_hudPanel orderFrontRegardless];
    }
}

- (void)onHudDisplayLink:(CADisplayLink *)link {
    CFTimeInterval now = link.timestamp;
    float dt = (_hudLastTs > 0.0) ? static_cast<float>(now - _hudLastTs) : (1.0f / 120.0f);
    _hudLastTs = now;
    float bands[AudioRecorder::kBands];
    for (int k = 0; k < AudioRecorder::kBands; ++k) bands[k] = _recorder.live_bands[k].load(std::memory_order_relaxed);
    if (![_hudView tickWithBands:bands level:_recorder.live_level.load(std::memory_order_relaxed)
                            mode:_hudMode locked:_hudLocked dt:dt]) {
        [_hudLink invalidate]; _hudLink = nil; _hudLastTs = 0.0;
        _hudMode = HudMode::Hidden;
        [self destroyHudPanel];  // Reclaim Retina IOSurface & CoreAnimation backing store while hidden
        [self scheduleIdlePressureRelief];
    }
}

- (void)ensureHudTimerRunning {
    if (_hudLink || !_hudView) return;
    _hudLastTs = 0.0;
    _hudLink = [_hudView displayLinkWithTarget:self selector:@selector(onHudDisplayLink:)];
    if (@available(macOS 14.0, *)) _hudLink.preferredFrameRateRange = CAFrameRateRangeMake(80.0f, 120.0f, 120.0f);
    [_hudLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)showHudProcessing:(BOOL)processing locked:(BOOL)locked {
    _hudLocked = locked; ++_copiedToken;
    [self ensureHudView];
    if (!processing) { _hudMode = HudMode::Recording; [_hudView beginEnterLocked:locked]; }
    else             { _hudMode = HudMode::Processing; }
    [self presentHudPanelOnActiveSpace];
    [self ensureHudTimerRunning];
}

- (void)showHudCopied {
    _hudLocked = NO; _hudMode = HudMode::Copied;
    uint64_t tok = ++_copiedToken;
    [self ensureHudView];
    [_hudView beginCopied];
    [self presentHudPanelOnActiveSpace];
    [self ensureHudTimerRunning];
    [self setIconActive:NO ready:(_engine.session != nullptr)];
    __weak VoxController * weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 520 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        VoxController * s = weakSelf;
        if (s && s->_copiedToken == tok && !s->_recording) [s hideHud];
    });
}

- (void)hideHud {
    if (_hudMode != HudMode::Hidden) { _hudMode = HudMode::Closing; [_hudView beginClose]; [self ensureHudTimerRunning]; }
    if (!_recording && _latencyActivity) { [[NSProcessInfo processInfo] endActivity:_latencyActivity]; _latencyActivity = nil; }
    [self setIconActive:NO ready:(_engine.session != nullptr)];
}

- (void)ensurePermissionsAndTap {
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL) {}];
    }
    if (!AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{(__bridge id) kAXTrustedCheckOptionPrompt : @YES})) {
        vlog("waiting for Accessibility permission...");
        _permTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer * t) {
            if (AXIsProcessTrusted()) { [t invalidate]; self->_permTimer = nil; [self installEventTap]; [self rebuildMenu]; }
        }];
        return;
    }
    [self installEventTap];
}

- (void)installEventTap {
    if (_eventTap) return;
    _eventTap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                                 CGEventMaskBit(kCGEventFlagsChanged) | CGEventMaskBit(kCGEventKeyDown),
                                 event_tap_cb, (__bridge void *) self);
    if (!_eventTap) { vlog("failed to create CGEventTap (check Accessibility)"); return; }
    _tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, _eventTap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), _tapSource, kCFRunLoopCommonModes);
    CGEventTapEnable(_eventTap, true);
    vlog("listening (hold Fn / double-tap Fn / Esc cancel / Opt+Shift+V paste last)");
}

- (void)beginSessionLocked:(BOOL)locked {
    if (_recording || !_engine.session) {
        if (!_engine.session) vlog("ignored fn_down (model still loading)");
        return;
    }
    _recording = true; _locked = locked; _recStarted = Clock::now();
    uint64_t sid = ++_sessionId;
    if (!_latencyActivity) {
        _latencyActivity = [[NSProcessInfo processInfo]
            beginActivityWithOptions:(NSActivityUserInitiated | NSActivityLatencyCritical) reason:@"Vox active dictation"];
    }
    _engine.notify_recording_started(sid);
    vlog("[#%llu] fn_down (locked=%d)", static_cast<unsigned long long>(sid), locked ? 1 : 0);

    std::string mic_uid = _cfg.mic_uid;
    dispatch_async(_audioQueue, ^{
        if (!self->_recorder.start(mic_uid, sid)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_sessionId == sid && self->_recording) {
                    self->_recording = self->_locked = false;
                    self->_engine.notify_recording_cancelled();
                    [self hideHud];
                }
            });
        }
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_sessionId == sid && self->_recording) {
            [self setIconActive:YES ready:YES];
            [self showHudProcessing:NO locked:locked];
            play_blip(true, self->_cfg.sounds, self->_cfg.sound_volume);
        }
    });
}

- (void)endSessionCommit:(BOOL)commit reason:(const char *)reason {
    if (!_recording) return;
    _recording = _locked = false;
    uint64_t sid = _sessionId;
    auto released_at = Clock::now();
    vlog("[#%llu] %s (%s, held=%lldms)", static_cast<unsigned long long>(sid),
         commit ? "commit" : "cancel", reason, ms_since(_recStarted));

    NSRunningApplication * front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    NSString * ns_app = front.localizedName ?: front.bundleIdentifier;
    std::string app_name = ns_app ? [ns_app UTF8String] : "";

    if (!commit) {
        _engine.notify_recording_cancelled();
        dispatch_async(_audioQueue, ^{ (void) self->_recorder.stop(sid); });
        dispatch_async(dispatch_get_main_queue(), ^{ if (!self->_recording) [self hideHud]; });
        return;
    }

    _engine.notify_commit_pending();

    dispatch_async(dispatch_get_main_queue(), ^{
        play_blip(false, self->_cfg.sounds, self->_cfg.sound_volume);
        if (!self->_recording) [self showHudProcessing:YES locked:NO];
    });

    auto probe = std::make_shared<TargetProbe>();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        @autoreleasepool {
            auto ax0 = Clock::now();
            std::string app = app_name;
            InputTarget t = detect_focused_target(&app);
            probe->finish(t, std::move(app), static_cast<int>(ms_since(ax0)));
        }
    });

    dispatch_async(_audioQueue, ^{
        int stop_ms = 0; size_t last_voice = 0;
        std::vector<float> pcm = self->_recorder.stop(sid, &stop_ms, &last_voice);
        float peak = 0.0f;
        for (float s : pcm) peak = std::max(peak, std::fabs(s));
        if (pcm.size() < 800 || peak < 0.0005f) {
            vlog("[#%llu] drop (samples=%zu peak=%.5f stop=%dms)", static_cast<unsigned long long>(sid), pcm.size(), peak, stop_ms);
            self->_engine.notify_recording_cancelled();
            dispatch_async(dispatch_get_main_queue(), ^{ if (!self->_recording) [self hideHud]; });
            return;
        }
        self->_engine.enqueue({sid, std::move(pcm), last_voice, released_at, app_name, stop_ms, probe});
    });
}

- (void)pasteLast {
    if (!_recent.empty()) deliver_text_now(to_ns(_recent.front()), detect_focused_target(nullptr));
}

- (void)copyHistoryItem:(NSMenuItem *)sender {
    if (sender.tag >= 0 && static_cast<size_t>(sender.tag) < _recent.size()) {
        NSPasteboard * pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:to_ns(_recent[sender.tag]) forType:NSPasteboardTypeString];
    }
}

- (void)toggleOption:(NSMenuItem *)sender {
    switch (sender.tag) {
        case 0: _cfg.minimal_punctuation = !_cfg.minimal_punctuation; break;
        case 1: _cfg.lowercase           = !_cfg.lowercase;           break;
        case 2: _cfg.clean_fillers       = !_cfg.clean_fillers;       break;
        case 3: _cfg.live_transcript     = !_cfg.live_transcript;     break;
        case 4: _cfg.sounds              = !_cfg.sounds;              break;
    }
    _engine.update_config(_cfg);
    save_config_toggles(_cfg);
    [self rebuildMenu];
}

- (void)reloadConfig:(id)sender { (void) sender; _cfg = load_config(); _engine.update_config(_cfg); [self rebuildMenu]; }
- (void)openConfig:(id)sender { (void) sender; [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:@(config_file_path().c_str())]]; }
- (void)quitApp:(id)sender { (void) sender; [NSApp terminate:nil]; }

- (void)rebuildMenu {
    if (!_statusItem) return;
    NSMenu * menu = [[NSMenu alloc] init];
    NSString * status = !_engine.session ? @"Vox — Loading ANE model…"
                      : !_eventTap       ? @"Vox — Waiting for Accessibility…"
                      : _lastTotalMs > 0 ? [NSString stringWithFormat:@"Vox — Ready (last: %dms infer / %dms total)", _lastInferMs, _lastTotalMs]
                                         : @"Vox — Ready (hold Fn)";
    NSMenuItem * hdr = [[NSMenuItem alloc] initWithTitle:status action:nil keyEquivalent:@""];
    hdr.enabled = NO;
    [menu addItem:hdr];
    [menu addItem:[NSMenuItem separatorItem]];

    if (!_recent.empty()) {
        for (size_t i = 0; i < std::min<size_t>(5, _recent.size()); ++i) {
            NSString * title = to_ns(_recent[i]);
            if (title.length > 54) title = [[title substringToIndex:[title rangeOfComposedCharacterSequenceAtIndex:54].location] stringByAppendingString:@"…"];
            NSMenuItem * it = [[NSMenuItem alloc] initWithTitle:title action:@selector(copyHistoryItem:) keyEquivalent:@""];
            it.target = self; it.tag = static_cast<NSInteger>(i);
            [menu addItem:it];
        }
        [menu addItem:[NSMenuItem separatorItem]];
    }

    auto add_item = [&](NSString * t, SEL sel, NSInteger tag, int state = -1, NSString * key = @"") {
        NSMenuItem * it = [[NSMenuItem alloc] initWithTitle:t action:sel keyEquivalent:key];
        it.target = self; it.tag = tag;
        if (state >= 0) it.state = state ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:it];
    };
    add_item(@"Minimal punctuation",   @selector(toggleOption:), 0, _cfg.minimal_punctuation);
    add_item(@"Lowercase",             @selector(toggleOption:), 1, _cfg.lowercase);
    add_item(@"Clean fillers (uh/um)", @selector(toggleOption:), 2, _cfg.clean_fillers);
    add_item(@"Live transcript",       @selector(toggleOption:), 3, _cfg.live_transcript);
    add_item(@"Sounds",                @selector(toggleOption:), 4, _cfg.sounds);
    [menu addItem:[NSMenuItem separatorItem]];
    add_item(@"Open config.json", @selector(openConfig:),   0);
    add_item(@"Reload config",    @selector(reloadConfig:), 0);
    [menu addItem:[NSMenuItem separatorItem]];
    add_item(@"Quit Vox",         @selector(quitApp:),      0, -1, @"q");
    _statusItem.menu = menu;
}

@end

int main(int argc, const char ** argv) {
    if (argc >= 2 && std::strcmp(argv[1], "--history") == 0) {
        auto items = load_recent_history(argc >= 3 ? static_cast<size_t>(std::max(1, std::atoi(argv[2]))) : 10);
        for (size_t i = 0; i < items.size(); ++i) std::printf("%zu. %s\n", i + 1, items[i].c_str());
        return 0;
    }
    if (argc >= 3 && (std::strcmp(argv[1], "--bench") == 0 || std::strcmp(argv[1], "--bench-cold") == 0)) {
        const bool cold_mode = (std::strcmp(argv[1], "--bench-cold") == 0);
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        Config cfg = load_config();
        std::vector<float> pcm;
        if (!load_wav_16k(argv[2], pcm)) { std::fprintf(stderr, "vox: failed to load wav %s\n", argv[2]); return 1; }
        VoxEngine engine;
        if (!engine.load(cfg)) return 1;
        for (int i = 1; i <= 3; ++i) {
            id<NSObject> act = nil;
            if (cold_mode) {
                std::this_thread::sleep_for(std::chrono::milliseconds(3000));
                act = [[NSProcessInfo processInfo]
                    beginActivityWithOptions:(NSActivityUserInitiated | NSActivityLatencyCritical) reason:@"Vox bench cold"];
                engine.prewarm_sync(std::max(32, static_cast<int>((pcm.size() + 1279) / 1280)), true, true);
            }
            int ms = 0; StageTimings stg{};
            auto t0 = Clock::now();
            std::string raw = engine.run_once(pcm, cfg, ms, &stg);
            double wall_ms = std::chrono::duration<double, std::milli>(Clock::now() - t0).count();
            if (act) [[NSProcessInfo processInfo] endActivity:act];
            std::printf("run %d: wall=%.2f ms (mel=%.2f enc=%.2f dec=%.2f) | raw=\"%s\" | final=\"%s\"\n",
                        i, wall_ms, stg.mel_ms, stg.encode_ms, stg.decode_ms, raw.c_str(), postprocess_text(raw, cfg).c_str());
        }
        engine.shutdown();
        return 0;
    }
    @autoreleasepool {
        NSApplication * app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        VoxController * ctrl = [[VoxController alloc] init];
        app.delegate = ctrl;
        [app run];
    }
    return 0;
}
