#include <ctype.h>
#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#if defined(NARUTO_IOS_PGO_GENERATE)
extern void __llvm_profile_set_filename(const char *Name);
#endif

static const char *kCurrentMetalCache = "native-metal-pipelines-v25_6.metallib";
static const char *kCurrentMetalStamp = ".metal_a19_v25_6";

static void ensure_dir(const char *path) {
    mkdir(path, 0755);
}

static char *trim_inplace(char *s) {
    while (*s && isspace((unsigned char)*s)) s++;
    size_t len = strlen(s);
    while (len > 0 && isspace((unsigned char)s[len - 1])) {
        s[--len] = '\0';
    }
    return s;
}

static void prune_metal_caches(const char *cache_dir, int keep_current) {
    DIR *d = opendir(cache_dir);
    if (!d) return;
    struct dirent *ent = NULL;
    while ((ent = readdir(d)) != NULL) {
        const char *name = ent->d_name;
        int is_cache = (strncmp(name, "native-metal-pipelines", 22) == 0);
        int is_stamp = (strncmp(name, ".metal_a19_v", 12) == 0);
        if (!is_cache && !is_stamp) continue;
        if (is_cache) {
            size_t nlen = strlen(name);
            if (nlen < 9 || strcmp(name + nlen - 9, ".metallib") != 0) continue;
            if (keep_current && strcmp(name, kCurrentMetalCache) == 0) continue;
        } else if (keep_current && strcmp(name, kCurrentMetalStamp) == 0) {
            continue;
        }
        char full[PATH_MAX];
        snprintf(full, sizeof(full), "%s/%s", cache_dir, name);
        if (unlink(full) == 0) {
            fprintf(stderr, "[ios_bootstrap] removed stale Metal cache artifact: %s\n", name);
        }
    }
    closedir(d);
}

static void apply_toggles_file(const char *toggles_path) {
    FILE *f = fopen(toggles_path, "r");
    if (!f) return;

    char line[256];
    while (fgets(line, sizeof(line), f)) {
        char *p = trim_inplace(line);
        if (!p[0] || p[0] == '#') continue;
        char *eq = strchr(p, '=');
        if (!eq) continue;
        *eq = '\0';
        char *key = trim_inplace(p);
        char *val = trim_inplace(eq + 1);
        if (strcmp(key, "MTL_HUD") == 0 || strcmp(key, "MTL_HUD_ENABLED") == 0) {
            if (strcmp(val, "1") == 0 || strcmp(val, "true") == 0 || strcmp(val, "on") == 0) {
                setenv("MTL_HUD_ENABLED", "1", 1);
                fprintf(stderr, "[ios_bootstrap] ios_toggles.cfg: MTL_HUD_ENABLED=1\n");
            } else {
                unsetenv("MTL_HUD_ENABLED");
            }
        } else if ((strcmp(key, "FPS") == 0 || strcmp(key, "NARUTO_IOS_FPS_HUD") == 0) && val[0]) {
            setenv("NARUTO_IOS_FPS_HUD", val, 1);
        } else if (strcmp(key, "WIDE") == 0 && val[0]) {
            setenv("NARUTO_IOS_WIDE", val, 1);
        } else if ((strcmp(key, "FPS_CAP") == 0 || strcmp(key, "NARUTO_IOS_FPS_CAP") == 0) && val[0]) {
            setenv("NARUTO_IOS_FPS_CAP", val, 1);
        }
    }
    fclose(f);
}

static void apply_ios_env_file(const char *env_path, const char *cache_dir,
                               const char *cfg_path, const char *cfg_stamp) {
    if (access(env_path, F_OK) != 0) {
        FILE *tmpl = fopen(env_path, "w");
        if (tmpl) {
            fputs(
                "# Optional low-level overrides for Naruto Rise iOS (A19 v25.8 WARMUP)\n"
                "# Live toggles (Wide, 60/30 FPS, FPS HUD, Metal HUD) are in SETTINGS -> DISPLAY & HUD overlay.\n"
                "# Remove '#' from any line and relaunch in LiveContainer (no IPA rebuild needed):\n"
                "# NARUTO_IOS_FPS_CAP=60          # 60 (default) or 30 (cool Konoha mode, 1v1 combat stays 60 FPS)\n"
                "# NARUTO_IOS_MSAA=1              # 1=1x Locked 60 FPS (default), 2=2x, 4=4x\n"
                "# NARUTO_IOS_SHADOW_SCALE=0.5    # Char shadow RT scale: 0.5=fast default, 1.0=native\n"
                "# NARUTO_IOS_AUX_SCALE=0.5       # Bloom pyramid scale (0.25..1.0, default: 0.5)\n"
                "# NARUTO_IOS_MAIN_SCALE=1.0      # Optional fixed main 3D RT scale (0.5..1.0, default: 1.0)\n"
                "# NARUTO_IOS_INSTANCING=1        # Hardware instancing + index coalescing (0=off, default: 1)\n"
                "# NARUTO_IOS_OPAQUE_BUCKETS=16   # 16-slot opaque instancing cache (1=legacy 1-slot, default: 16)\n"
                "# NARUTO_IOS_SHADER_WARMUP=1     # Startup multi-threaded PSO warmup + progress bar (0=off, default: 1)\n"
                "# NARUTO_IOS_ASYNC_ENC=1         # Dedicated P-core SPSC Metal encoder thread (0=off, default: 1)\n"
                "# NARUTO_IOS_SHADER_AUDIT=0      # Set 1 for one-shot Top-15 shader dump in ios_stdio.log\n"
                "# NARUTO_IOS_MAX_AF=4            # Max anisotropic filtering (1..16, default: 4)\n"
                "# NARUTO_IOS_DISTANT_LOD=1       # Adaptive mipmap LOD floor under GPU load (0=off)\n"
                "# NARUTO_IOS_METAL_SCALE=1.8     # CAMetalLayer UI scale (default 1.8, native 3.0)\n"
                "# NARUTO_IOS_LOCK_60HZ=1         # Metal present pacing (afterMinimumDuration=12.5ms; 0=off)\n"
                "# NARUTO_IOS_MIDPASS_KICK=1100   # Monolithic-pass CB kick threshold (0=off, default: 1100)\n"
                "# NARUTO_IOS_MIDFRAME_KICK=650   # Pass-boundary CB kick threshold (0=off, default: 650)\n"
                "# NARUTO_IOS_LOSSLESS_TEX=1      # Apple A19 Hardware Lossless AFBC textures (0=off)\n"
                "# NARUTO_IOS_RT_HEAP=1           # 48MB Private MTLHeap for RT pool (0=off)\n"
                "# NARUTO_IOS_MATH_HOOKS=1        # ARM64 NEON matrix/octree hooks (0=off)\n"
                "# NARUTO_IOS_HEAP_BITMAP=1       # 64-bit free-page bitmap in BaseHeap (0=off)\n"
                "# NARUTO_IOS_PHYS_POOL=1         # 16MB physical memory pool cache (0=off)\n"
                "# MTL_HUD_ENABLED=1              # Force Apple Metal Performance HUD at boot\n"
                "# SDL_AUDIO_CATEGORY=playback    # Play audio even with iPhone Silent switch ON\n"
                "# SDL_AUDIO_DEVICE_SAMPLE_FRAMES=1024 # Audio buffer (2048 if BGM crackles)\n"
                "# CLEAR_PIPELINE_CACHE=1         # Wipe cached Metal pipelines on next launch\n"
                "# RESET_TOML=1                   # Reset narutorise.toml to A19 defaults\n",
                tmpl
            );
            fclose(tmpl);
        }
        return;
    }

    FILE *f = fopen(env_path, "r");
    if (!f) return;

    char line[1024];
    while (fgets(line, sizeof(line), f)) {
        char *p = trim_inplace(line);
        if (!p[0] || p[0] == '#') continue;
        char *hash = strchr(p, '#');
        if (hash) {
            *hash = '\0';
            p = trim_inplace(p);
        }
        char *eq = strchr(p, '=');
        if (!eq) continue;
        *eq = '\0';
        char *key = trim_inplace(p);
        char *val = trim_inplace(eq + 1);
        if (!key[0]) continue;

        if (strcmp(key, "CLEAR_PIPELINE_CACHE") == 0 && strcmp(val, "1") == 0) {
            prune_metal_caches(cache_dir, 0);
            continue;
        }
        if (strcmp(key, "RESET_TOML") == 0 && strcmp(val, "1") == 0) {
            unlink(cfg_path);
            unlink(cfg_stamp);
            fprintf(stderr, "[ios_bootstrap] ios_env.txt scheduled narutorise.toml reset\n");
            continue;
        }

        setenv(key, val, 1);
        fprintf(stderr, "[ios_bootstrap] ios_env.txt override: %s=%s\n", key, val);
    }
    fclose(f);
}

static void write_a19_default_toml(const char *cfg_path, const char *user_dir,
                                   const char *cache_dir, const char *game_dir) {
    FILE *f = fopen(cfg_path, "w");
    if (!f) return;
    fprintf(f,
        "# Auto-generated for iOS (Apple A19 v25.8 WARMUP Native Metal 3)\n"
        "user_data_root = \"%s\"\n"
        "cache_root = \"%s\"\n"
        "custom_game_root = \"%s\"\n"
        "renderer = \"native\"\n"
        "native_backend = \"vulkan\"\n"
        "fps_limit = 60\n"
        "frame_rate = 60\n"
        "vsync = true\n"
        "triple_buffering = true\n"
        "max_frame_latency = 2\n"
        "skip_intro_videos = true\n"
        "resolution_scale = 1\n"
        "draw_resolution_scale_x = 1\n"
        "draw_resolution_scale_y = 1\n"
        "msaa_samples = 1\n"
        "anisotropic_override = 3\n"
        "present_effect = \"bilinear\"\n"
        "swap_post_effect = \"none\"\n"
        "present_dither = false\n"
        "transparency_antialiasing = false\n"
        "sentry_enabled = false\n"
        "sentry_prompted = true\n"
        "crash_reporting = false\n"
        "shader_compilation_indicator = false\n"
        "log_level = \"error\"\n"
        "log_verbose = false\n",
        user_dir, cache_dir, game_dir);
    fclose(f);
}

static int migrate_existing_toml_inplace(const char *cfg_path) {
    FILE *in = fopen(cfg_path, "r");
    if (!in) return 0;
    if (fseek(in, 0, SEEK_END) != 0) { fclose(in); return 0; }
    long sz = ftell(in);
    if (sz <= 0 || sz > 262144) { fclose(in); return 0; }
    rewind(in);
    char *buf = (char *)malloc((size_t)sz + 1);
    if (!buf) { fclose(in); return 0; }
    size_t rd = fread(buf, 1, (size_t)sz, in);
    fclose(in);
    buf[rd] = '\0';

    int changed = 0;
    char tmp_path[PATH_MAX];
    snprintf(tmp_path, sizeof(tmp_path), "%s.tmp", cfg_path);
    FILE *out = fopen(tmp_path, "w");
    if (!out) {
        free(buf);
        return 0;
    }
    int has_shader_ind = (strstr(buf, "shader_compilation_indicator") != NULL);
    int has_sentry_prompted = (strstr(buf, "sentry_prompted") != NULL);
    int has_sentry_enabled = (strstr(buf, "sentry_enabled") != NULL);
    int has_msaa = (strstr(buf, "msaa_samples") != NULL);
    char *line = buf;
    while (line && *line) {
        char *nl = strchr(line, '\n');
        if (nl) *nl = '\0';
        if (strstr(line, "present_effect = \"none\"")) {
            fputs("present_effect = \"bilinear\"\n", out);
            changed = 1;
        } else if (strstr(line, "msaa_samples") && !strstr(line, "= 1") && !strstr(line, "=1")) {
            fputs("msaa_samples = 1\n", out);
            changed = 1;
        } else if (strstr(line, "fps_limit") && strstr(line, "120")) {
            fputs("fps_limit = 60\n", out);
            changed = 1;
        } else if (strstr(line, "frame_rate") && strstr(line, "120")) {
            fputs("frame_rate = 60\n", out);
            changed = 1;
        } else if (strstr(line, "shader_compilation_indicator") && strstr(line, "true")) {
            fputs("shader_compilation_indicator = false\n", out);
            changed = 1;
        } else if (strstr(line, "sentry_prompted") && strstr(line, "false")) {
            fputs("sentry_prompted = true\n", out);
            changed = 1;
        } else if (strstr(line, "sentry_enabled") && strstr(line, "true")) {
            fputs("sentry_enabled = false\n", out);
            changed = 1;
        } else {
            fputs(line, out);
            fputc('\n', out);
        }
        line = nl ? (nl + 1) : NULL;
    }
    if (!has_msaa) { fputs("msaa_samples = 1\n", out); changed = 1; }
    if (!has_shader_ind) { fputs("shader_compilation_indicator = false\n", out); changed = 1; }
    if (!has_sentry_prompted) { fputs("sentry_prompted = true\n", out); changed = 1; }
    if (!has_sentry_enabled) { fputs("sentry_enabled = false\n", out); changed = 1; }
    fclose(out);
    free(buf);
    if (changed && rename(tmp_path, cfg_path) == 0) {
        return 1;
    }
    unlink(tmp_path);
    return 0;
}

__attribute__((constructor(101)))
static void naruto_ios_a19_bootstrap(void) {
#if defined(__APPLE__)
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#if defined(__aarch64__) && !defined(NARUTO_IOS_PERM_FZ_OFF)
    {
        unsigned long long fpcr = 0;
        __asm__ __volatile__("mrs %0, fpcr" : "=r"(fpcr));
        fpcr |= (1ULL << 24) | (1ULL << 25) | (1ULL << 19); /* FZ | DN | FZ16 */
        __asm__ __volatile__("msr fpcr, %0" : : "r"(fpcr));
    }
#endif
#endif

    /* Clean SDL3/iOS & runtime defaults */
    setenv("REX_NATIVE_HITCH_LOG", "0", 0);
    setenv("SDL_IOS_HIDE_HOME_INDICATOR", "2", 1);
    setenv("SDL_HINT_IOS_HIDE_HOME_INDICATOR", "2", 1);
    setenv("SDL_AUDIO_CATEGORY", "soloambient", 1);
    setenv("SDL_HINT_AUDIO_CATEGORY", "soloambient", 1);
    setenv("SDL_AUDIO_DEVICE_SAMPLE_FRAMES", "1024", 0);
    setenv("SDL_HINT_AUDIO_DEVICE_SAMPLE_FRAMES", "1024", 0);
    setenv("SDL_VIDEO_ALLOW_SCREENSAVER", "0", 1);
    setenv("SDL_HINT_VIDEO_ALLOW_SCREENSAVER", "0", 1);

    const char *home = getenv("HOME");
    if (!home || !home[0]) {
        return;
    }

    char docs[PATH_MAX];
    char game_dir[PATH_MAX];
    char user_dir[PATH_MAX];
    char cache_dir[PATH_MAX];
    char logs_dir[PATH_MAX];
    char cfg_path[PATH_MAX];
    char cfg_stamp[PATH_MAX];
    char loc_path[PATH_MAX];
    char toggles_path[PATH_MAX];
    char env_path[PATH_MAX];
    char stdio_log[PATH_MAX];
    char metal_stamp[PATH_MAX];

    snprintf(docs, sizeof(docs), "%s/Documents", home);
    snprintf(game_dir, sizeof(game_dir), "%s/game", docs);
    snprintf(user_dir, sizeof(user_dir), "%s/user", docs);
    snprintf(cache_dir, sizeof(cache_dir), "%s/cache", user_dir);
    snprintf(logs_dir, sizeof(logs_dir), "%s/logs", user_dir);
    snprintf(cfg_path, sizeof(cfg_path), "%s/narutorise.toml", user_dir);
    snprintf(cfg_stamp, sizeof(cfg_stamp), "%s/.a19_toml_v23_10", user_dir);
    snprintf(loc_path, sizeof(loc_path), "%s/data_location.json", docs);
    snprintf(toggles_path, sizeof(toggles_path), "%s/ios_toggles.cfg", user_dir);
    snprintf(env_path, sizeof(env_path), "%s/ios_env.txt", user_dir);
    snprintf(stdio_log, sizeof(stdio_log), "%s/ios_stdio.log", logs_dir);
    snprintf(metal_stamp, sizeof(metal_stamp), "%s/%s", cache_dir, kCurrentMetalStamp);

    ensure_dir(docs);
    ensure_dir(game_dir);
    ensure_dir(user_dir);
    ensure_dir(cache_dir);
    ensure_dir(logs_dir);

    int log_fd = open(stdio_log, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (log_fd >= 0) {
        dup2(log_fd, STDOUT_FILENO);
        dup2(log_fd, STDERR_FILENO);
        if (log_fd > STDERR_FILENO) {
            close(log_fd);
        }
        setvbuf(stdout, NULL, _IOFBF, 16384);
        setvbuf(stderr, NULL, _IOLBF, 0);
        fprintf(stderr, "[ios_bootstrap] v25.8-WARMUP-A19 Metal3 fpsCap=60(live30) warmup=1 mpKick=1100 mfKick=650 bkt16=1 preBlitBuf=1 neon2=1 auxScale=0.5 shScale=0.5 dLod=1 lossless=1 rtHeap=48MB msaaCap=1x af=4x permFZ=1 heapBmp=1 physPool=1 mathHooks=1 audio=48k/1024f\n");
    }
#if defined(NARUTO_IOS_PGO_GENERATE)
    {
        char pgo_dir[PATH_MAX];
        char pgo_pat[PATH_MAX];
        snprintf(pgo_dir, sizeof(pgo_dir), "%s/pgo", user_dir);
        ensure_dir(pgo_dir);
        snprintf(pgo_pat, sizeof(pgo_pat), "%s/naruto_%%m.profraw", pgo_dir);
        setenv("LLVM_PROFILE_FILE", pgo_pat, 1);
        __llvm_profile_set_filename(pgo_pat);
        fprintf(stderr, "[ios_pgo] PGO instrumentation ACTIVE -> %s\n", pgo_pat);
    }
#endif

    if (access(metal_stamp, F_OK) != 0) {
        prune_metal_caches(cache_dir, 1);
        FILE *ms = fopen(metal_stamp, "w");
        if (ms) {
            fputs("v25_6\n", ms);
            fclose(ms);
        }
    }

    apply_toggles_file(toggles_path);
    apply_ios_env_file(env_path, cache_dir, cfg_path, cfg_stamp);

    setenv("XDG_CONFIG_HOME", user_dir, 1);
    setenv("XDG_DATA_HOME", user_dir, 1);
    setenv("XDG_CACHE_HOME", cache_dir, 1);
    chdir(docs);

    FILE *loc = fopen(loc_path, "w");
    if (loc) {
        fprintf(loc, "{\"version\": 1, \"mode\": \"custom\", \"path\": \"%s\"}\n", user_dir);
        fclose(loc);
    }

    if (access(cfg_path, F_OK) != 0) {
        write_a19_default_toml(cfg_path, user_dir, cache_dir, game_dir);
        FILE *cs = fopen(cfg_stamp, "w");
        if (cs) {
            fputs("v23_10\n", cs);
            fclose(cs);
        }
        fprintf(stderr, "[ios_bootstrap] Wrote A19 Native Metal default narutorise.toml\n");
    } else if (access(cfg_stamp, F_OK) != 0) {
        int migrated = migrate_existing_toml_inplace(cfg_path);
        FILE *cs = fopen(cfg_stamp, "w");
        if (cs) {
            fputs("v23_10\n", cs);
            fclose(cs);
        }
        fprintf(stderr, "[ios_bootstrap] Preserved user narutorise.toml (migrated=%d)\n", migrated);
    }
}
