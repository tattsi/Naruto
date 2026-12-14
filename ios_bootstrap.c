#include <ctype.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <pthread.h>
#include <unistd.h>
#if defined(NARUTO_IOS_PGO_GENERATE)
extern void __llvm_profile_set_filename(const char *Name);
#endif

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
        } else if (strcmp(key, "NARUTO_IOS_METALFX") == 0 && val[0]) {
            setenv("NARUTO_IOS_METALFX", val, 1);

        /* MSAA is controlled by narutorise.toml (SETTINGS -> QUALITY) or explicit ios_env.txt override */
        } else if ((strcmp(key, "FPS") == 0 || strcmp(key, "NARUTO_IOS_FPS_HUD") == 0) && val[0]) {
            setenv("NARUTO_IOS_FPS_HUD", val, 1);
        } else if (strcmp(key, "WIDE") == 0 && val[0]) {
            setenv("NARUTO_IOS_WIDE", val, 1);
        } else if ((strcmp(key, "DRAW_DIST") == 0 || strcmp(key, "NARUTO_IOS_DRAW_DIST") == 0) && val[0]) {
            setenv("NARUTO_IOS_DRAW_DIST", val, 1);
        } else if ((strcmp(key, "FPS_CAP") == 0 || strcmp(key, "NARUTO_IOS_FPS_CAP") == 0) && val[0]) {
            setenv("NARUTO_IOS_FPS_CAP", val, 1);
        }
    }
    fclose(f);
}

static void migrate_stale_ios_env_once(const char *env_path, const char *env_stamp) {
    if (access(env_stamp, F_OK) == 0) return;
    if (access(env_path, F_OK) == 0) {
        FILE *in = fopen(env_path, "r");
        if (in) {
            if (fseek(in, 0, SEEK_END) == 0) {
                long sz = ftell(in);
                if (sz > 0 && sz <= 262144) {
                    rewind(in);
                    char *buf = (char *)malloc((size_t)sz + 1);
                    if (buf) {
                        size_t rd = fread(buf, 1, (size_t)sz, in);
                        buf[rd] = '\0';
                        char tmp_path[PATH_MAX];
                        snprintf(tmp_path, sizeof(tmp_path), "%s.tmp", env_path);
                        FILE *out = fopen(tmp_path, "w");
                        int changed = 0;
                        if (out) {
                            char *line = buf;
                            while (line && *line) {
                                char *nl = strchr(line, '\n');
                                if (nl) *nl = '\0';
                                char *p = line;
                                while (*p == ' ' || *p == '\t') ++p;
                                if (strncmp(p, "NARUTO_IOS_RESIDENCY_SET=0", 26) == 0 ||
                                    strncmp(p, "NARUTO_IOS_60HZ=0", 17) == 0) {
                                    fprintf(out, "# [auto-disabled v23.15] %s\n", line);
                                    changed = 1;
                                } else {
                                    fputs(line, out);
                                    fputc('\n', out);
                                }
                                line = nl ? (nl + 1) : NULL;
                            }
                            fclose(out);
                            if (changed && rename(tmp_path, env_path) == 0) {
                                fprintf(stderr, "[ios_bootstrap] Auto-migrated stale v23.10 ios_env.txt overrides (re-enabled hybrid rset)\n");
                            } else {
                                unlink(tmp_path);
                            }
                        }
                        free(buf);
                    }
                }
            }
            fclose(in);
        }
    }
    FILE *st = fopen(env_stamp, "w");
    if (st) {
        fputs("v23_15\n", st);
        fclose(st);
    }
}

static void apply_ios_env_file(const char *env_path, const char *pipe_cache, const char *cache_dir, const char *cfg_path, const char *cfg_stamp) {
    if (access(env_path, F_OK) != 0) {
        FILE *tmpl = fopen(env_path, "w");
        if (tmpl) {
            fputs(
                "# Optional low-level overrides for Naruto Rise iOS (A19 v23.19 DRAW-DIST+30HZ-LOCK+MIDPASS-KICK+LOSSLESS-AFBC)\n"
                "# Resolution, MSAA, MetalFX and Wide are controlled directly inside the game's DISPLAY / QUALITY menus.\n"
                "# Remove '#' from any line and relaunch in LiveContainer (no IPA rebuild needed):\n"
                "# NARUTO_IOS_BACKEND=vulkan      # uncomment to fall back to MoltenVK/Vulkan (default: metal)\n"
                "# NARUTO_IOS_METALFX=0           # 0=OFF (default, fastest 1-pass bilinear), 1=MetalFX Spatial\n"
                "# NARUTO_IOS_DEFERRED_PASS=0     # v23.16 OFF by default in 1x MSAA (direct GPU streaming; set 1 to re-enable)\n"
                "# NARUTO_IOS_INLINE_MSAA_RESOLVE=1 # v19 inline TBDR hardware MSAA resolve inside draw pass (def: 1)\n"
                "# NARUTO_IOS_OPAQUE_FIRST=1      # F1 solid-before-foliage Early-Z sorting inside pass (default: 1)\n"
                "# NARUTO_IOS_TRIM_CONST=1        # v21 per-shader SPIR-V max_reg constant trimming (default: 1)\n"
                "# NARUTO_IOS_CULL_DEAD_DRAWS=1   # v21 CPU cull dead draws with colorMask=0 & no Z/S write (default: 1)\n"
                "# NARUTO_IOS_LOCK_60HZ=1         # v23.16 Hard 60 Hz Metal lock (afterMinimumDuration=14.5ms + CADisplayLink; 0=off)\n"
                "# NARUTO_IOS_DISPLAYLINK=0       # OFF by default (iOS 27 safe; set 1 for fixed-60Hz CAMetalDisplayLink)\n"
                "# NARUTO_IOS_MSAA=1              # v23.0 Ironclad MSAA cap: 1=1x Locked 60 FPS (default), 2=2x, 4=4x\n"
                "# NARUTO_IOS_SHADOW_SCALE=0.5    # v23.16 Char shadow RT scale: 0.5=128/64px fast default, 1.0=native\n"
                "# NARUTO_IOS_DEPTH_BIAS_SCALE=1.0 # v23.10 Multiplier for D3D9->D32F depth_bias (-1.0 flips sign)\n"
                "# NARUTO_IOS_DEPTH_SLOPE_SCALE=1.0 # v23.10 Multiplier for slope-scaled depth bias\n"
                "# NARUTO_IOS_DEPTH_BIAS_CLAMP=0.0 # v23.10 Optional Metal setDepthBias clamp (default: 0.0)\n"
                "# NARUTO_IOS_DEPTH_CLAMP=0       # v23.10 Depth clamp: 0=Clip (def), 1=depth_only, 2=biased, 3=all\n"
                "# NARUTO_IOS_MATH_HOOKS=1        # v23.1 ARM64 NEON matrix mul & octree C++ hooks (0=off, default: 1)\n"
                "# NARUTO_IOS_HEAP_BITMAP=1       # v23.2 64-bit free-page bitmap in BaseHeap::AllocRange (0=off, default: 1)\n"
                "# NARUTO_IOS_PHYS_POOL=1         # v23.2 16MB kernel physical memory pool cache (0=off, default: 1)\n"
                "# NARUTO_IOS_MAX_AF=4            # v23.0 Max anisotropic filtering on cool tier (1..16, default: 4)\n"
                "# NARUTO_IOS_SHADOW_RR=1         # v23.17 Round-Robin NPC shadows (128x128 50%/frame, Hero 256x256 stays 60Hz; 0=off)\n"
                "# NARUTO_IOS_LOSSLESS_TEX=1      # v23.17 Apple A19 Hardware Lossless AFBC textures (0=legacy PixelFormatView)\n"
                "# NARUTO_IOS_RT_HEAP=1           # v23.17 48MB Private MTLHeap for RT pool & resolve targets (0=off)\n"
                "# NARUTO_IOS_SHADOW_HALFRATE=0   # v20 Legacy global 30Hz shadows OFF by default\n"
                "# NARUTO_IOS_AUX_RT_SCALE=1      # v23.18 bloom/blur pyramid RT scaling, 720p/UI untouched (default: 1)\n"
                "# NARUTO_IOS_AUX_SCALE=0.5       # v23.18 bloom pyramid scale factor (0.5..1.0, default: 0.5)\n"
                "# NARUTO_IOS_DRAW_DIST=2         # v23.19 Konoha octree Draw Distance: 0=Ultra(100%), 1=High(80%), 2=Med(65%), 3=Low(50%)\n"
                "# NARUTO_IOS_FPS_CAP=60          # v23.19 Live GPU frame rate lock: 60 (default) or 30 (cool mode, -50% GPU)\n"
                "# NARUTO_IOS_DISTANT_LOD=1       # v23.18 adaptive mipmap LOD floor on large world textures under load (0=off)\n"
                "# NARUTO_IOS_MIDPASS_KICK=1100   # v23.18 1x-MSAA mid-scene Konoha CB kick threshold (0=off, default: 1100)\n"
                "# NARUTO_IOS_RESIDENCY_SET=1     # v23.12 Hybrid ResidencySet (static=rset, shadow/resolved=useResource; 0=full)\n"
                "# NARUTO_IOS_SWAP_RESOLVE=1      # v23.12 Zero-Blit RT texture pool swap on full ClearSurfaces (default: 1)\n"
                "# NARUTO_IOS_MIDFRAME_KICK=500   # v23.12 triple mid-frame GPU kick threshold (0=off, default: 500)\n"
                "# NARUTO_IOS_RP_AUDIT=1          # v23.12 one-shot 1-frame render pass graph log (default: 1)\n"
                "# NARUTO_IOS_TEX_DEDUP=1         # set 0 to disable 64-bit texture content dedup (default: 1)\n"
                "# NARUTO_IOS_LAZY_RESOLVE=1      # set 0 to disable Lazy CoW 1x color resolve (default: 1)\n"
                "# NARUTO_IOS_LATE_DRAWABLE=1     # set 0 to acquire drawable before 3D CB commit (default: 1)\n"
                "# NARUTO_IOS_THERMAL_MIP=1       # set 0 to keep trilinear mip filter on Fair/Serious (default: 1)\n"
                "# NARUTO_IOS_UPLOAD_WC=1         # set 0 to disable WriteCombined upload pages (default: 1)\n"
                "# NARUTO_IOS_SMART_CONST=1       # set 0 to disable VS/PS/Shared constant dedup (default: 1)\n"
                "# NARUTO_IOS_STORE_DONTCARE=1    # set 0 to disable stencil/color DontCare store actions (default: 1)\n"
                "# NARUTO_IOS_IMP_CACHE=1         # set 0 to disable ObjC IMP encoder cache (default: 1)\n"
                "# NARUTO_IOS_PRIVATE_TEX=1       # set 0 to force all Shared textures (default: 1 Hybrid Ring)\n"
                "# NARUTO_IOS_FP16_MSAA_RESOLVE=1 # set 0 to fall back to StoreAndMultisampleResolve (default: 1 FP16)\n"
                "# NARUTO_IOS_LAZY_AFBC=0         # keep 0 (1 causes magenta corner artifact on A19)\n"
                "# NARUTO_IOS_DIAG_1X1_TEX=1      # diagnostic: force 1x1 textures to measure bandwidth\n"
                "# NARUTO_IOS_DIAG_NULL_PS=1      # diagnostic: skip fragment shading\n"
                "# NARUTO_IOS_DIAG_SKIP_DRAW=1    # diagnostic: skip draw calls to measure pure CPU\n"
                "# NARUTO_IOS_METAL_SCALE=1.8   # CAMetalLayer UI scale (default 1.8 = 1573x724, native 3.0)\n"
                "# NARUTO_IOS_VSYNC=0           # set 0 to force Vulkan IMMEDIATE present mode\n"
                "# NARUTO_IOS_MASK_SUBOPTIMAL=0 # set 0 to disable steady-state SUBOPTIMAL mask\n"
                "# MTL_HUD_ENABLED=1\n"
                "# MVK_CONFIG_USE_MTLHEAP=0     # set 0 to test disabling MTLHeap (default 2)\n"
                "# MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS=0 # set 0 to test disabling arg buffers (default 1)\n"
                "# NARUTO_IOS_DROP_DEPTH_STORE=1 # set 1 to test dropping depth/stencil storeOp (TBDR test)\n"
                "# NARUTO_IOS_VK_PROF=0         # set 0 after benchmarking for raw zero-proxy vkCmd*\n"
                "# NARUTO_IOS_THERMAL_AF=0      # set 0 to disable thermal-aware AF cap on Fair/Serious\n"
                "# MVK_CONFIG_FAST_MATH_ENABLED=2 # set 2 if any shadow glitch (default 1)\n"
                "# MVK_CONFIG_FULL_IMAGE_VIEW_SWIZZLE=1 # set 1 if any color/icon swapped (default 0)\n"
                "# MVK_CONFIG_PREFILL_METAL_COMMAND_BUFFERS=0 # keep 0 (1 causes black screen)\n"
                "# SDL_AUDIO_CATEGORY=playback  # audio even with iPhone Silent switch ON\n"
                "# SDL_AUDIO_DEVICE_SAMPLE_FRAMES=1024 # audio buffer frames (1024=21ms, 2048=42ms if BGM crackles)\n"
                "# MVK_CONFIG_LOG_LEVEL=1\n"
                "# CLEAR_PIPELINE_CACHE=1\n"
                "# RESET_TOML=1\n",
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
            if (unlink(pipe_cache) == 0) {
                fprintf(stderr, "[ios_bootstrap] ios_env.txt cleared Vulkan pipeline cache: %s\n", pipe_cache);
            }
            static const char *kAllMetalCaches[] = {
                "native-metal-pipelines.metallib",
                "native-metal-pipelines-v16.metallib",
                "native-metal-pipelines-v18.metallib",
                "native-metal-pipelines-v19.metallib",
                "native-metal-pipelines-v20.metallib",
                "native-metal-pipelines-v20_2.metallib",
                "native-metal-pipelines-v21_0.metallib",
                "native-metal-pipelines-v21_1.metallib",
                "native-metal-pipelines-v22_0.metallib",
                "native-metal-pipelines-v22_1.metallib",
                "native-metal-pipelines-v22_2.metallib",
                "native-metal-pipelines-v22_3.metallib",
                "native-metal-pipelines-v22_5.metallib",
                "native-metal-pipelines-v23_0.metallib",
                "native-metal-pipelines-v23_1.metallib",
                "native-metal-pipelines-v23_2.metallib",
                "native-metal-pipelines-v23_3.metallib",
                "native-metal-pipelines-v23_4.metallib",
                "native-metal-pipelines-v23_8.metallib",
                "native-metal-pipelines-v23_9.metallib",
                "native-metal-pipelines-v23_10.metallib",
                "native-metal-pipelines-v23_16.metallib",
                "native-metal-pipelines-v23_17.metallib",
            };
            for (size_t ci = 0; ci < sizeof(kAllMetalCaches) / sizeof(kAllMetalCaches[0]); ++ci) {
                char mp[PATH_MAX];
                snprintf(mp, sizeof(mp), "%s/%s", cache_dir, kAllMetalCaches[ci]);
                if (unlink(mp) == 0) {
                    fprintf(stderr, "[ios_bootstrap] ios_env.txt cleared Metal pipeline cache: %s\n", mp);
                }
            }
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
        "# Auto-generated for iOS (Apple A19 v23.10 A19-MAX-CPU+GPU METAL 3)\n"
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

    /* 1. Оптимальный профиль MoltenVK под Apple A19 */
    setenv("MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS", "1", 1);
    setenv("MVK_CONFIG_USE_MTLHEAP", "2", 1);
    setenv("MVK_CONFIG_USE_COMMAND_POOLING", "1", 1);
    setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS", "0", 1);
    setenv("MVK_CONFIG_PREFILL_METAL_COMMAND_BUFFERS", "0", 1);
    setenv("MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION", "1", 1);
    setenv("MVK_CONFIG_FAST_MATH_ENABLED", "1", 1);
    setenv("MVK_CONFIG_FULL_IMAGE_VIEW_SWIZZLE", "0", 1);
    setenv("MVK_CONFIG_PERFORMANCE_TRACKING", "0", 1);
    setenv("MVK_CONFIG_LOG_LEVEL", "0", 1);
    setenv("MVK_CONFIG_DEBUG", "0", 1);
    setenv("MVK_CONFIG_RESUME_LOST_DEVICE", "1", 1);
    setenv("MVK_CONFIG_DISPLAY_WATERMARK", "0", 1);
    setenv("MVK_CONFIG_MAX_ACTIVE_METAL_COMMAND_BUFFERS_PER_QUEUE", "64", 1);

    setenv("NARUTO_IOS_VSYNC", "1", 0);
    setenv("REX_NATIVE_HITCH_LOG", "0", 0);

    /* 2. Поведение SDL3/iOS */
    setenv("SDL_IOS_HIDE_HOME_INDICATOR", "2", 1);
    setenv("SDL_HINT_IOS_HIDE_HOME_INDICATOR", "2", 1);
    setenv("SDL_AUDIO_CATEGORY", "soloambient", 1);
    setenv("SDL_HINT_AUDIO_CATEGORY", "soloambient", 1);
    setenv("SDL_AUDIO_DEVICE_SAMPLE_FRAMES", "1024", 0);
    setenv("SDL_HINT_AUDIO_DEVICE_SAMPLE_FRAMES", "1024", 0);
    setenv("SDL_VIDEO_ALLOW_SCREENSAVER", "0", 1);
    setenv("SDL_HINT_VIDEO_ALLOW_SCREENSAVER", "0", 1);

    /* 3. Песочница iOS */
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
    char env_stamp[PATH_MAX];
    char stdio_log[PATH_MAX];
    char pipe_cache[PATH_MAX];
    char pipe_stamp[PATH_MAX];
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
    snprintf(env_stamp, sizeof(env_stamp), "%s/.a19_env_v23_15", user_dir);
    snprintf(stdio_log, sizeof(stdio_log), "%s/ios_stdio.log", logs_dir);
    snprintf(pipe_cache, sizeof(pipe_cache), "%s/native-vulkan-pipelines.bin", cache_dir);
    snprintf(pipe_stamp, sizeof(pipe_stamp), "%s/.mvk_a19_v12_3", cache_dir);
    snprintf(metal_stamp, sizeof(metal_stamp), "%s/.metal_a19_v23_17", cache_dir);

    ensure_dir(docs);
    ensure_dir(game_dir);
    ensure_dir(user_dir);
    ensure_dir(cache_dir);
    ensure_dir(logs_dir);

    /* 4. Буферизованный лог */
    int log_fd = open(stdio_log, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (log_fd >= 0) {
        dup2(log_fd, STDOUT_FILENO);
        dup2(log_fd, STDERR_FILENO);
        if (log_fd > STDERR_FILENO) {
            close(log_fd);
        }
        setvbuf(stdout, NULL, _IOFBF, 16384);
        setvbuf(stderr, NULL, _IOLBF, 0);
        fprintf(stderr, "[ios_bootstrap] v23.19-DRAW-DIST+30HZ-LOCK+MIDPASS-KICK+LOSSLESS-AFBC dd=Med(live) fpsCap=60(live30) lock60Hz=1 mpKick=1100 auxScale=0.5 dLod=1 lossless=1 rtHeap=48MB shRR=1 earlyZ=1 batchRset=1 swapRes=multi fsSwap=1 preKick=1 trim16=1 msaaCap=1x shScale=0.5x bias24=1 af=4x swipe=CADL-xCloud ios27Safe=1 fp16=fast-color cpuFull=1 permFZ=1 heapBmp=1 physPool=1 mathHooks=1 roConst=1 cgFlavor=1 noStrictAlias=1 audio=48k/1024f\n");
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

    /* 5. Одноразовый сброс кеша пайплайнов при смене флагов MoltenVK */
    if (access(pipe_stamp, F_OK) != 0) {
        if (unlink(pipe_cache) == 0) {
            fprintf(stderr, "[ios_bootstrap] cleared stale pipeline cache: %s\n", pipe_cache);
        }
        FILE *st = fopen(pipe_stamp, "w");
        if (st) {
            fputs("v12_3_prefill0_mtlheap2_fm1\n", st);
            fclose(st);
        }
    }

    /* 5b. Одноразовая очистка старых Metal PSO кэшей при переходе на v23.10 FINAL */
    if (access(metal_stamp, F_OK) != 0) {
        static const char *kOldMetalCaches[] = {
            "native-metal-pipelines.metallib",
            "native-metal-pipelines-v16.metallib",
            "native-metal-pipelines-v18.metallib",
            "native-metal-pipelines-v19.metallib",
            "native-metal-pipelines-v20.metallib",
            "native-metal-pipelines-v20_2.metallib",
            "native-metal-pipelines-v21_0.metallib",
            "native-metal-pipelines-v21_1.metallib",
            "native-metal-pipelines-v22_0.metallib",
            "native-metal-pipelines-v22_1.metallib",
            "native-metal-pipelines-v22_2.metallib",
            "native-metal-pipelines-v22_3.metallib",
            "native-metal-pipelines-v22_5.metallib",
            "native-metal-pipelines-v23_0.metallib",
            "native-metal-pipelines-v23_1.metallib",
            "native-metal-pipelines-v23_2.metallib",
            "native-metal-pipelines-v23_3.metallib",
            "native-metal-pipelines-v23_4.metallib",
            "native-metal-pipelines-v23_8.metallib",
            "native-metal-pipelines-v23_9.metallib",
            "native-metal-pipelines-v23_10.metallib",
            "native-metal-pipelines-v23_16.metallib",
        };
        for (size_t ci = 0; ci < sizeof(kOldMetalCaches) / sizeof(kOldMetalCaches[0]); ++ci) {
            char mp[PATH_MAX];
            snprintf(mp, sizeof(mp), "%s/%s", cache_dir, kOldMetalCaches[ci]);
            if (unlink(mp) == 0) {
                fprintf(stderr, "[ios_bootstrap] cleared stale Metal pipeline cache: %s\n", mp);
            }
        }
        FILE *ms = fopen(metal_stamp, "w");
        if (ms) {
            fputs("v23_17_lossless_afbc_mtlheap_earlyz_rrsh\n", ms);
            fclose(ms);
        }
    }

    /* 6. Чтение UI-тумблеров и ручных overrides из ios_env.txt */
    migrate_stale_ios_env_once(env_path, env_stamp);
    apply_toggles_file(toggles_path);
    apply_ios_env_file(env_path, pipe_cache, cache_dir, cfg_path, cfg_stamp);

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
        fprintf(stderr, "[ios_bootstrap] Wrote A19 v23.10 A19-MAX-CPU+GPU Native Metal default narutorise.toml (msaa=1x, latency=2, effect=bilinear, post=none)\n");
    } else if (access(cfg_stamp, F_OK) != 0) {
        int migrated = migrate_existing_toml_inplace(cfg_path);
        FILE *cs = fopen(cfg_stamp, "w");
        if (cs) {
            fputs("v23_10\n", cs);
            fclose(cs);
        }
        fprintf(stderr, "[ios_bootstrap] Preserved user narutorise.toml (v23.10 msaa=1x/present_effect migrated=%d)\n", migrated);
    }
}
