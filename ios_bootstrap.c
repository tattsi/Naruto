#include <ctype.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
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

static void apply_ios_env_file(const char *env_path, const char *pipe_cache) {
    if (access(env_path, F_OK) != 0) {
        FILE *tmpl = fopen(env_path, "w");
        if (tmpl) {
            fputs(
                "# Hot-reload env overrides for Naruto Rise iOS (applied every launch, no IPA rebuild needed)\n"
                "# Uncomment any line (remove '#') and relaunch the app in LiveContainer:\n"
                "# MTL_HUD_ENABLED=1\n"
                "# MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS=1\n"
                "# MVK_CONFIG_USE_MTLHEAP=1\n"
                "# MVK_CONFIG_FAST_MATH_ENABLED=2\n"
                "# MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS=1\n"
                "# MVK_CONFIG_LOG_LEVEL=3\n"
                "# CLEAR_PIPELINE_CACHE=1\n",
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

        setenv(key, val, 1);
        fprintf(stderr, "[ios_bootstrap] ios_env.txt override: %s=%s\n", key, val);
    }
    fclose(f);
}

__attribute__((constructor(101)))
static void naruto_ios_a19_bootstrap(void) {
    /* 1. Базовый конфиг MoltenVK под Apple A19:
     *    Argument Buffers = 1 обязателен для descriptor indexing (32 сэмплера в шейдере).
     *    Fast Math = 2 (ON_DEMAND) бережёт точность NaN/depth в Xbox 360 шейдерах. */
    setenv("MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS", "1", 1);
    setenv("MVK_CONFIG_USE_MTLHEAP", "0", 1);
    setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS", "0", 1);
    setenv("MVK_CONFIG_PREFILL_METAL_COMMAND_BUFFERS", "0", 1);
    setenv("MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION", "1", 1);
    setenv("MVK_CONFIG_FAST_MATH_ENABLED", "2", 1);
    setenv("MVK_CONFIG_FULL_IMAGE_VIEW_SWIZZLE", "1", 1);
    setenv("MVK_CONFIG_PERFORMANCE_TRACKING", "0", 1);
    setenv("MVK_CONFIG_LOG_LEVEL", "2", 1);
    setenv("MVK_CONFIG_DEBUG", "0", 1);
    setenv("MVK_CONFIG_RESUME_LOST_DEVICE", "1", 1);
    setenv("MVK_CONFIG_DISPLAY_WATERMARK", "0", 1);
    setenv("MVK_CONFIG_MAX_ACTIVE_METAL_COMMAND_BUFFERS_PER_QUEUE", "64", 1);

    /* 2. Поведение SDL3/iOS: скрытие полоски Home, звук в беззвучном режиме и запрет гашения экрана */
    setenv("SDL_IOS_HIDE_HOME_INDICATOR", "2", 1);
    setenv("SDL_HINT_IOS_HIDE_HOME_INDICATOR", "2", 1);
    setenv("SDL_AUDIO_CATEGORY", "playback", 1);
    setenv("SDL_HINT_AUDIO_CATEGORY", "playback", 1);
    setenv("SDL_VIDEO_ALLOW_SCREENSAVER", "0", 1);
    setenv("SDL_HINT_VIDEO_ALLOW_SCREENSAVER", "0", 1);

    /* 3. Песочница iOS: актуальный путь к Documents (виден в «Файлах») */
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
    char loc_path[PATH_MAX];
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
    snprintf(loc_path, sizeof(loc_path), "%s/data_location.json", docs);
    snprintf(env_path, sizeof(env_path), "%s/ios_env.txt", user_dir);
    snprintf(stdio_log, sizeof(stdio_log), "%s/ios_stdio.log", logs_dir);
    snprintf(pipe_cache, sizeof(pipe_cache), "%s/native-vulkan-pipelines.bin", cache_dir);
    snprintf(pipe_stamp, sizeof(pipe_stamp), "%s/.mvk_argbuf_v1", cache_dir);

    ensure_dir(docs);
    ensure_dir(game_dir);
    ensure_dir(user_dir);
    ensure_dir(cache_dir);
    ensure_dir(logs_dir);

    /* 4. Перехватываем stdout/stderr (MoltenVK, SDL3, mach_vm, assert) в файл */
    int log_fd = open(stdio_log, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (log_fd >= 0) {
        dup2(log_fd, STDOUT_FILENO);
        dup2(log_fd, STDERR_FILENO);
        if (log_fd > STDERR_FILENO) {
            close(log_fd);
        }
        setvbuf(stdout, NULL, _IONBF, 0);
        setvbuf(stderr, NULL, _IONBF, 0);
        fprintf(stderr, "[ios_bootstrap] v3 mvk_argbuf=1 fast_math=2 hot_env=%s stdio=%s\n", env_path, stdio_log);
    }

    /* 5. Одноразовый сброс старого кеша пайплайнов от сборки с argbuf=0 */
    if (access(pipe_stamp, F_OK) != 0) {
        if (unlink(pipe_cache) == 0) {
            fprintf(stderr, "[ios_bootstrap] cleared stale pipeline cache: %s\n", pipe_cache);
        }
        FILE *st = fopen(pipe_stamp, "w");
        if (st) {
            fputs("argbuf=1\n", st);
            fclose(st);
        }
    }

    /* 6. Горячие переопределения из Documents/user/ios_env.txt (без пересборки IPA!) */
    apply_ios_env_file(env_path, pipe_cache);

    setenv("XDG_CONFIG_HOME", user_dir, 1);
    setenv("XDG_DATA_HOME", user_dir, 1);
    setenv("XDG_CACHE_HOME", cache_dir, 1);
    chdir(docs);

    /* Актуализируем путь при каждом запуске (важно после переустановки IPA) */
    FILE *loc = fopen(loc_path, "w");
    if (loc) {
        fprintf(loc, "{\"version\": 1, \"mode\": \"custom\", \"path\": \"%s\"}\n", user_dir);
        fclose(loc);
    }

    /* Стартовый конфиг под A19 при первом запуске */
    if (access(cfg_path, F_OK) != 0) {
        FILE *f = fopen(cfg_path, "w");
        if (f) {
            fprintf(f,
                "# Auto-generated for iOS (Apple A19)\n"
                "user_data_root = \"%s\"\n"
                "cache_root = \"%s\"\n"
                "custom_game_root = \"%s\"\n"
                "renderer = \"native\"\n"
                "native_backend = \"vulkan\"\n"
                "fps_limit = 60\n"
                "frame_rate = 60\n"
                "vsync = true\n"
                "skip_intro_videos = true\n"
                "resolution_scale = 1\n"
                "log_level = \"info\"\n"
                "log_verbose = false\n",
                user_dir, cache_dir, game_dir);
            fclose(f);
        }
    }
}
