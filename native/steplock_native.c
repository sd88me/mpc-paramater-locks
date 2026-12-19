/* Step Lock native helper.
 *
 * MPC 3.11 controller scripts cannot read files, but they can load a native library with
 * package.loadlib and they can load a Lua file with loadfile. This library is the bridge:
 * steplock_unpack() reads the gzip track file the script saved with mpc.project.SaveTrack and
 * writes it back out as a Lua chunk that returns the track's JSON text as one string.
 *
 * It uses no Lua API at all (it ignores its lua_State argument and returns 0 results), so it does
 * not depend on how MPC built its Lua. Paths are fixed because a function with no Lua API cannot
 * take arguments. Errors are reported through the output file: it then returns nil and a message.
 * MPC writes the saved track in the background, so a file that is missing or not complete yet is
 * reported as "not ready" (the script tries again), and a file that was read is deleted so the next
 * read can never pick up an old copy.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <zlib.h>

#define IN_PATH  "/tmp/steplock-track.xtk"
#define OUT_PATH "/tmp/steplock-track.lua"
#define TMP_PATH "/tmp/steplock-track.lua.tmp"

typedef struct lua_State lua_State;

static void write_result(const char *body, size_t len, int level, const char *err)
{
    FILE *f = fopen(TMP_PATH, "wb");
    if (!f) return;
    if (err) {
        fprintf(f, "return nil, \"%s\"\n", err);
    } else {
        fputs("return [", f);
        for (int i = 0; i < level; i++) fputc('=', f);
        fputc('[', f);
        fwrite(body, 1, len, f);
        fputc(']', f);
        for (int i = 0; i < level; i++) fputc('=', f);
        fputs("]\n", f);
    }
    fclose(f);
    rename(TMP_PATH, OUT_PATH);
}

/* Smallest long-bracket level whose closing bracket "]==...]" does not occur in the text. */
static int bracket_level(const char *s, size_t n)
{
    for (int level = 1; level < 64; level++) {
        int found = 0;
        for (size_t i = 0; i + level + 1 < n && !found; i++) {
            if (s[i] != ']') continue;
            int k = 1;
            while (k <= level && s[i + k] == '=') k++;
            if (k == level + 1 && s[i + k] == ']') found = 1;
        }
        if (!found) return level;
    }
    return -1;
}

__attribute__((visibility("default")))
int steplock_unpack(lua_State *L)
{
    (void)L;
    gzFile gz = gzopen(IN_PATH, "rb");
    if (!gz) { write_result(NULL, 0, 0, "not ready: no saved track"); return 0; }
    size_t cap = 1 << 20, len = 0;
    char *buf = malloc(cap);
    if (!buf) { gzclose(gz); write_result(NULL, 0, 0, "out of memory"); return 0; }
    for (;;) {
        if (cap - len < 65536) {
            char *nb = realloc(buf, cap * 2);
            if (!nb) { free(buf); gzclose(gz); write_result(NULL, 0, 0, "out of memory"); return 0; }
            buf = nb;
            cap *= 2;
        }
        int r = gzread(gz, buf + len, (unsigned)(cap - len));
        if (r < 0) { free(buf); gzclose(gz); write_result(NULL, 0, 0, "not ready: gzip incomplete"); return 0; }
        if (r == 0) break;
        len += (size_t)r;
    }
    gzclose(gz);
    /* The JSON follows five header lines (ACVS, version, data type, json, platform). */
    size_t start = 0;
    for (int line = 0; line < 5 && start < len; line++) {
        char *nl = memchr(buf + start, '\n', len - start);
        if (!nl) { start = len; break; }
        start = (size_t)(nl - buf) + 1;
    }
    if (start >= len || buf[start] != '{') {
        free(buf);
        write_result(NULL, 0, 0, "not ready: no JSON yet");
        return 0;
    }
    size_t end = len;
    while (end > start && (buf[end - 1] == '\n' || buf[end - 1] == '\r' || buf[end - 1] == ' ')) end--;
    if (buf[end - 1] != '}') { free(buf); write_result(NULL, 0, 0, "not ready: JSON incomplete"); return 0; }
    int level = bracket_level(buf + start, len - start);
    if (level < 0) { free(buf); write_result(NULL, 0, 0, "no safe bracket level"); return 0; }
    write_result(buf + start, len - start, level, NULL);
    free(buf);
    unlink(IN_PATH);
    return 0;
}
