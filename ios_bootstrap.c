#include <ctype.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <pthread.h>
#include <unistd.h>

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
        if (strcmp(key, "MTL_HUD") == 0) {
            if (strcmp(val, "1") == 0) {
                setenv("MTL_HUD_ENABLED", "1", 1);
                fprintf(stderr, "[ios_bootstrap] ios_toggles.cfg: MTL_HUD_ENABLED=1\n");
            } else {
                unsetenv("MTL_HUD_ENABLED");
            }
        } else if (strcmp(key, "SCALE") == 0 && val[0]) {
            double sc = strtod(val, NULL);
            if (sc >= 1.0 && sc <= 4.0) {
                setenv("NARUTO_IOS_METAL_SCALE", val, 1);
                fprintf(stderr, "[ios_bootstrap] ios_toggles.cfg: NARUTO_IOS_METAL_SCALE=%s\n", val);
            }
        }
    }
    fclose(f);
}

static void apply_ios_env_file(const char *env_path, const char *pipe_cache, const char *cfg_stamp) {
    if (access(env_path, F_OK) != 0) {
        FILE *tmpl = fopen(env_path, "w");
        if (tmpl) {
            fputs(
                "# Hot-reload performance & debug overrides for Naruto Rise iOS (A19 v12 MAX100)\n"
                "# Remove '#' from any line and relaunch in LiveContainer (no IPA rebuild needed):\n"
                "# NARUTO_IOS_METAL_SCALE=2.0   # 1.5=cold/ultra-stable, 2.0=default sharp 60fps, 3.0=native 3K\n"
                "# NARUTO_IOS_VSYNC=1           # set 1 to force FIFO VSync (default 0 = IMMEDIATE + 60fps cap)\n"
                "# MTL_HUD_ENABLED=1\n"
                "# MVK_CONFIG_PREFILL_METAL_COMMAND_BUFFERS=0   # set 0 if any stutter/glitch (default 1)\n"
                "# MVK_CONFIG_FULL_IMAGE_VIEW_SWIZZLE=1         # set 1 if any color/icon looks swapped (default 0, HW swizzle)\n"
                "# MVK_CONFIG_FAST_MATH_ENABLED=2               # set 2 if any shadow glitch occurs (default 1)\n"
                "# MVK_CONFIG_USE_MTLHEAP=2\n"
                "# SDL_AUDIO_CATEGORY=playback                  # uncomment for audio with iPhone Silent switch ON\n"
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
                fprintf(stderr, "[ios_bootstrap] ios_env.txt cleared pipeline cache: %s\n", pipe_cache);
            }
            continue;
        }
        if (strcmp(key, "RESET_TOML") == 0 && strcmp(val, "1") == 0) {
            if (unlink(cfg_stamp) == 0) {
                fprintf(stderr, "[ios_bootstrap] ios_env.txt scheduled narutorise.toml reset\n");
            }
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
        "# Auto-generated for iOS (Apple A19 100%% Tuned)\n"
        "user_data_root = \"%s\"\n"
        "cache_root = \"%s\"\n"
        "custom_game_root = \"%s\"\n"
        "renderer = \"native\"\n"
        "native_backend = \"vulkan\"\n"
        "fps_limit = 60\n"
        "frame_rate = 60\n"
        "vsync = false\n"
        "triple_buffering = true\n"
        "max_frame_latency = 3\n"
        "skip_intro_videos = true\n"
        "resolution_scale = 1\n"
        "log_level = \"error\"\n"
        "log_verbose = false\n",
        user_dir, cache_dir, game_dir);
    fclose(f);
}

__attribute__((constructor(101)))
static void naruto_ios_a19_bootstrap(void) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    /* 1. Максимальный профиль MoltenVK под Apple A19:
     *    - USE_METAL_ARGUMENT_BUFFERS = 1: обязателен для 32-сэмплерного descriptor indexing
     *    - USE_MTLHEAP = 2: placement MTLHeap снижает оверхед аллокаций на unified RAM A19
     *    - LOG_LEVEL = 1: только ошибки (нулевой лог-спам при компиляции пайплайнов)
     *    - FAST_MATH = 2: ON_DEMAND (безопасная точность теней/глубины; в ios_env.txt можно задать 1)
     *    - CONCURRENT_COMPILATION = 1: компиляция MSL на всех ядрах A19 */
    setenv("MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS", "1", 1);
    setenv("MVK_CONFIG_USE_MTLHEAP", "2", 1);
    setenv("MVK_CONFIG_USE_COMMAND_POOLING", "1", 1);
    setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS", "0", 1);
    setenv("MVK_CONFIG_PREFILL_METAL_COMMAND_BUFFERS", "1", 1);
    setenv("MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION", "1", 1);
    setenv("MVK_CONFIG_FAST_MATH_ENABLED", "1", 1);
    setenv("MVK_CONFIG_FULL_IMAGE_VIEW_SWIZZLE", "0", 1);
    setenv("MVK_CONFIG_PERFORMANCE_TRACKING", "0", 1);
    setenv("MVK_CONFIG_LOG_LEVEL", "0", 1);
    setenv("MVK_CONFIG_DEBUG", "0", 1);
    setenv("MVK_CONFIG_RESUME_LOST_DEVICE", "1", 1);
    setenv("MVK_CONFIG_DISPLAY_WATERMARK", "0", 1);
    setenv("MVK_CONFIG_MAX_ACTIVE_METAL_COMMAND_BUFFERS_PER_QUEUE", "64", 1);

    /* 2. Поведение SDL3/iOS */
    setenv("SDL_IOS_HIDE_HOME_INDICATOR", "2", 1);
    setenv("SDL_HINT_IOS_HIDE_HOME_INDICATOR", "2", 1);
    setenv("SDL_AUDIO_CATEGORY", "soloambient", 1);
    setenv("SDL_HINT_AUDIO_CATEGORY", "soloambient", 1);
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
    char stdio_log[PATH_MAX];
    char pipe_cache[PATH_MAX];
    char pipe_stamp[PATH_MAX];

    snprintf(docs, sizeof(docs), "%s/Documents", home);
    snprintf(game_dir, sizeof(game_dir), "%s/game", docs);
    snprintf(user_dir, sizeof(user_dir), "%s/user", docs);
    snprintf(cache_dir, sizeof(cache_dir), "%s/cache", user_dir);
    snprintf(logs_dir, sizeof(logs_dir), "%s/logs", user_dir);
    snprintf(cfg_path, sizeof(cfg_path), "%s/narutorise.toml", user_dir);
    snprintf(cfg_stamp, sizeof(cfg_stamp), "%s/.a19_toml_v9", user_dir);
    snprintf(loc_path, sizeof(loc_path), "%s/data_location.json", docs);
    snprintf(toggles_path, sizeof(toggles_path), "%s/ios_toggles.cfg", user_dir);
    snprintf(env_path, sizeof(env_path), "%s/ios_env.txt", user_dir);
    snprintf(stdio_log, sizeof(stdio_log), "%s/ios_stdio.log", logs_dir);
    snprintf(pipe_cache, sizeof(pipe_cache), "%s/native-vulkan-pipelines.bin", cache_dir);
    snprintf(pipe_stamp, sizeof(pipe_stamp), "%s/.mvk_a19_v12", cache_dir);

    ensure_dir(docs);
    ensure_dir(game_dir);
    ensure_dir(user_dir);
    ensure_dir(cache_dir);
    ensure_dir(logs_dir);

    /* 4. Построчно-буферизованный лог (минимальный I/O оверхед) */
    int log_fd = open(stdio_log, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (log_fd >= 0) {
        dup2(log_fd, STDOUT_FILENO);
        dup2(log_fd, STDERR_FILENO);
        if (log_fd > STDERR_FILENO) {
            close(log_fd);
        }
        setvbuf(stdout, NULL, _IOLBF, 0);
        setvbuf(stderr, NULL, _IOLBF, 0);
        fprintf(stderr, "[ios_bootstrap] v12.0-max100 qos=UI vsync=false lat=3 prefill=1 hw_swiz=1 argbuf=1 mtlheap=2 cmd_pool=1 fast_math=1\n");
    }

    /* 5. Одноразовый сброс старого кеша пайплайнов от сборки с argbuf=0 */
    if (access(pipe_stamp, F_OK) != 0) {
        if (unlink(pipe_cache) == 0) {
            fprintf(stderr, "[ios_bootstrap] cleared stale pipeline cache: %s\n", pipe_cache);
        }
        FILE *st = fopen(pipe_stamp, "w");
        if (st) {
            fputs("v12_prefill1_hwswiz\n", st);
            fclose(st);
        }
    }

    /* 6. Сохранённые UI-тумблеры (WIDE / FPS / MTL_HUD) и ручные overrides из ios_env.txt */
    apply_toggles_file(toggles_path);
    apply_ios_env_file(env_path, pipe_cache, cfg_stamp);

    setenv("XDG_CONFIG_HOME", user_dir, 1);
    setenv("XDG_DATA_HOME", user_dir, 1);
    setenv("XDG_CACHE_HOME", cache_dir, 1);
    chdir(docs);

    FILE *loc = fopen(loc_path, "w");
    if (loc) {
        fprintf(loc, "{\"version\": 1, \"mode\": \"custom\", \"path\": \"%s\"}\n", user_dir);
        fclose(loc);
    }

    /* Генерируем оптимальный narutorise.toml при первом запуске или миграции v6 */
    if (access(cfg_path, F_OK) != 0 || access(cfg_stamp, F_OK) != 0) {
        write_a19_default_toml(cfg_path, user_dir, cache_dir, game_dir);
        FILE *cs = fopen(cfg_stamp, "w");
        if (cs) {
            fputs("v9\n", cs);
            fclose(cs);
        }
        fprintf(stderr, "[ios_bootstrap] Wrote A19 v12.0 default narutorise.toml (vsync=false, fps_limit=60, triple_buffering=true, max_frame_latency=3)\n");
    }
}
