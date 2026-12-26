#include "CGuard.h"
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHUNK ((uint32_t)1048576u)
#define MAX_FILE (UINT64_C(1) << 40)
#define MAX_PATH_BYTES 4096u
#define PATH_FUZZ_CASES 200000u
#define HEADER_FUZZ_CASES 100000u
#define CHUNK_FUZZ_CASES 300000u

static uint64_t rng_state = UINT64_C(0xC0FFEE20261203);
static unsigned path_explicit_cases;
static unsigned path_fuzz_accepts;
static unsigned header_explicit_cases;
static unsigned header_fuzz_accepts;
static unsigned chunk_explicit_cases;
static unsigned chunk_fuzz_accepts;

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #expr); \
        exit(1); \
    } \
} while (0)

static uint64_t random_u64(void) {
    uint64_t x = rng_state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng_state = x;
    return x * UINT64_C(2685821657736338717);
}

static int invariant_safe_path(const uint8_t *p, size_t n) {
    if (!p || n == 0 || n > MAX_PATH_BYTES || p[0] == '/' || p[n - 1] == '/') return 0;
    size_t start = 0;
    for (size_t i = 0; i <= n; ++i) {
        if (i < n && (p[i] < 32 || p[i] == 127 || p[i] == '\\' || p[i] == ':')) return 0;
        if (i == n || p[i] == '/') {
            size_t part = i - start;
            if (!part || part > 255) return 0;
            if ((part == 1 && p[start] == '.') ||
                (part == 2 && p[start] == '.' && p[start + 1] == '.')) return 0;
            if (p[i - 1] == '.' || p[i - 1] == ' ') return 0;
            start = i + 1;
        }
    }
    return 1;
}

static void expect_path(const uint8_t *p, size_t n, int expected) {
    int got = fm_safe_path(p, n);
    CHECK(got == expected);
    if (got) CHECK(invariant_safe_path(p, n));
    ++path_explicit_cases;
}

static void write_le(uint8_t *p, uint64_t v, size_t n) {
    for (size_t i = 0; i < n; ++i) p[i] = (uint8_t)(v >> (i * 8));
}

static void make_header(uint8_t h[32], uint32_t chunk, uint64_t size) {
    memset(h, 0, 32);
    memcpy(h, "FMV1", 4);
    write_le(h + 4, chunk, 4);
    write_le(h + 8, size, 8);
}

static void expect_header(const uint8_t *p, size_t n, int expected,
                          uint32_t expected_chunk, uint64_t expected_size) {
    uint32_t chunk = UINT32_C(0xA5A5A5A5);
    uint64_t size = UINT64_C(0xA5A5A5A5A5A5A5A5);
    int got = fm_parse_header(p, n, &chunk, &size);
    CHECK(got == expected);
    if (got) {
        CHECK(chunk == expected_chunk);
        CHECK(size == expected_size);
    } else {
        CHECK(chunk == UINT32_C(0xA5A5A5A5));
        CHECK(size == UINT64_C(0xA5A5A5A5A5A5A5A5));
    }
    ++header_explicit_cases;
}

static void expect_chunk(uint64_t size, uint32_t chunk, uint64_t index, int expected,
                         uint64_t expected_offset, uint32_t expected_length) {
    uint64_t offset = UINT64_C(0xA5A5A5A5A5A5A5A5);
    uint32_t length = UINT32_C(0xA5A5A5A5);
    int got = fm_chunk_range(size, chunk, index, &offset, &length);
    CHECK(got == expected);
    if (got) {
        CHECK(offset == expected_offset);
        CHECK(length == expected_length);
    } else {
        CHECK(offset == UINT64_C(0xA5A5A5A5A5A5A5A5));
        CHECK(length == UINT32_C(0xA5A5A5A5));
    }
    ++chunk_explicit_cases;
}

static void test_paths(void) {
    static const uint8_t empty[] = "";
    static const uint8_t basic[] = "clip.mp4";
    static const uint8_t nested[] = "folder/clip.mp4";
    static const uint8_t absolute[] = "/folder/clip.mp4";
    static const uint8_t doubled[] = "folder//clip.mp4";
    static const uint8_t trailing[] = "folder/";
    static const uint8_t dot[] = ".";
    static const uint8_t dotdot[] = "..";
    static const uint8_t inner_dot[] = "folder/.";
    static const uint8_t inner_dotdot[] = "folder/..";
    static const uint8_t trailing_dot[] = "folder/name.";
    static const uint8_t trailing_space[] = "folder/name ";
    static const uint8_t drive[] = "C:/folder/clip.mp4";
    static const uint8_t backslash[] = {'f', 'o', 'l', 'd', 'e', 'r', '\\', 'x'};
    static const uint8_t utf8[] = {
        0x72, 0xC3, 0xA9, 0x73, 0x75, 0x6D, 0xC3, 0xA9, 0x2F,
        0xE7, 0x8C, 0xAB, 0x2E, 0x6D, 0x70, 0x34
    };
    static const uint8_t colon[] = {'a', ':', 'b'};
    uint8_t controls[3] = {'a', 0, 'b'};
    uint8_t component255[255];
    uint8_t component256[256];
    uint8_t max_path[4096];
    uint8_t too_long[4097];
    size_t pos = 0;

    memset(component255, 'x', sizeof(component255));
    memset(component256, 'x', sizeof(component256));
    memset(too_long, 'a', sizeof(too_long));
    for (unsigned part = 0; part < 17; ++part) {
        if (part) max_path[pos++] = '/';
        memset(max_path + pos, 'a', 240);
        pos += 240;
    }
    CHECK(pos == sizeof(max_path));

    expect_path(NULL, 0, 0);
    expect_path(NULL, 5, 0);
    expect_path(empty, 0, 0);
    expect_path(basic, sizeof(basic) - 1, 1);
    expect_path(nested, sizeof(nested) - 1, 1);
    expect_path(absolute, sizeof(absolute) - 1, 0);
    expect_path(doubled, sizeof(doubled) - 1, 0);
    expect_path(trailing, sizeof(trailing) - 1, 0);
    expect_path(dot, sizeof(dot) - 1, 0);
    expect_path(dotdot, sizeof(dotdot) - 1, 0);
    expect_path(inner_dot, sizeof(inner_dot) - 1, 0);
    expect_path(inner_dotdot, sizeof(inner_dotdot) - 1, 0);
    expect_path(trailing_dot, sizeof(trailing_dot) - 1, 0);
    expect_path(trailing_space, sizeof(trailing_space) - 1, 0);
    expect_path(drive, sizeof(drive) - 1, 0);
    expect_path(backslash, sizeof(backslash), 0);
    expect_path(colon, sizeof(colon), 0);
    expect_path(utf8, sizeof(utf8), 1);
    expect_path(component255, sizeof(component255), 1);
    expect_path(component256, sizeof(component256), 0);
    expect_path(max_path, sizeof(max_path), 1);
    expect_path(too_long, sizeof(too_long), 0);

    for (unsigned c = 0; c < 32; ++c) {
        controls[1] = (uint8_t)c;
        expect_path(controls, sizeof(controls), 0);
    }
    controls[1] = 127;
    expect_path(controls, sizeof(controls), 0);
}

static void fuzz_paths(void) {
    uint8_t path[8192];
    for (unsigned it = 0; it < PATH_FUZZ_CASES; ++it) {
        size_t n;
        if (it % 10 == 0) n = 4090 + (size_t)(random_u64() % 100);
        else if (it % 3 == 0) n = (size_t)(random_u64() % sizeof(path));
        else n = (size_t)(random_u64() % 320);

        if (it & 1u) {
            for (size_t i = 0; i < n; ++i) {
                unsigned pick = (unsigned)(random_u64() % 100);
                if (pick < 60) path[i] = (uint8_t)('a' + random_u64() % 26);
                else if (pick < 70) path[i] = (uint8_t)('0' + random_u64() % 10);
                else if (pick < 80) path[i] = (uint8_t)"_-~"[random_u64() % 3];
                else if (pick < 87) path[i] = '/';
                else if (pick < 91) path[i] = '.';
                else if (pick < 94) path[i] = ' ';
                else if (pick < 96) path[i] = '\\';
                else if (pick < 98) path[i] = ':';
                else path[i] = (uint8_t)(random_u64() % 32);
            }
        } else {
            for (size_t i = 0; i < n; ++i) path[i] = (uint8_t)random_u64();
        }

        int got = fm_safe_path(path, n);
        CHECK(got == 0 || got == 1);
        if (got) {
            CHECK(invariant_safe_path(path, n));
            ++path_fuzz_accepts;
        }
    }
}

static void test_headers(void) {
    uint8_t h[64];
    make_header(h, CHUNK, 0);
    expect_header(h, 32, 1, CHUNK, 0);
    make_header(h, CHUNK, UINT64_C(1));
    expect_header(h, 32, 1, CHUNK, 1);
    make_header(h, CHUNK, UINT64_C(0x0000000102030405));
    expect_header(h, 32, 1, CHUNK, UINT64_C(0x0000000102030405));
    make_header(h, CHUNK, MAX_FILE);
    expect_header(h, 32, 1, CHUNK, MAX_FILE);
    make_header(h, CHUNK, MAX_FILE + UINT64_C(1));
    expect_header(h, 32, 0, 0, 0);
    make_header(h, CHUNK - 1, 99);
    expect_header(h, 32, 0, 0, 0);
    make_header(h, 0, 99);
    expect_header(h, 32, 0, 0, 0);
    make_header(h, CHUNK, 99);
    expect_header(h, 31, 0, 0, 0);
    expect_header(h, 33, 0, 0, 0);
    h[0] = 'X';
    expect_header(h, 32, 0, 0, 0);
    make_header(h, CHUNK, 3);
    expect_header(NULL, 32, 0, 0, 0);

    uint32_t c = UINT32_C(0x12345678);
    uint64_t s = UINT64_C(0x0123456789ABCDEF);
    CHECK(fm_parse_header(h, 32, NULL, &s) == 0);
    CHECK(s == UINT64_C(0x0123456789ABCDEF));
    CHECK(fm_parse_header(h, 32, &c, NULL) == 0);
    CHECK(c == UINT32_C(0x12345678));
    ++header_explicit_cases;
}

static void fuzz_headers(void) {
    uint8_t h[64];
    for (unsigned it = 0; it < HEADER_FUZZ_CASES; ++it) {
        size_t n = (size_t)(random_u64() % (sizeof(h) + 1));
        for (size_t i = 0; i < sizeof(h); ++i) h[i] = (uint8_t)random_u64();

        if (it % 4 == 0) {
            uint64_t size = random_u64() % (MAX_FILE + UINT64_C(2));
            make_header(h, CHUNK, size);
            n = 32;
        } else if (it % 4 == 1) {
            memcpy(h, "FMV1", 4);
            n = 32;
        }

        uint32_t chunk = UINT32_C(0xA5A5A5A5);
        uint64_t size = UINT64_C(0xA5A5A5A5A5A5A5A5);
        int got = fm_parse_header(h, n, &chunk, &size);
        CHECK(got == 0 || got == 1);
        if (got) {
            CHECK(n == 32);
            CHECK(chunk == CHUNK);
            CHECK(size <= MAX_FILE);
            ++header_fuzz_accepts;
        } else {
            CHECK(chunk == UINT32_C(0xA5A5A5A5));
            CHECK(size == UINT64_C(0xA5A5A5A5A5A5A5A5));
        }
    }
}

static void test_chunks(void) {
    uint64_t offset;
    uint32_t length;
    uint64_t last_index = MAX_FILE / CHUNK - 1;
    uint64_t last_offset = 64 + last_index * ((uint64_t)CHUNK + 28);

    expect_chunk(0, CHUNK, 0, 0, 0, 0);
    expect_chunk(1, CHUNK, 0, 1, 64, 1);
    expect_chunk(CHUNK, CHUNK, 0, 1, 64, CHUNK);
    expect_chunk(CHUNK, CHUNK, 1, 0, 0, 0);
    expect_chunk((uint64_t)CHUNK + 1, CHUNK, 0, 1, 64, CHUNK);
    expect_chunk((uint64_t)CHUNK + 1, CHUNK, 1, 1,
                 64 + (uint64_t)CHUNK + 28, 1);
    expect_chunk((uint64_t)CHUNK * 2 + 123, CHUNK, 2, 1,
                 64 + 2 * ((uint64_t)CHUNK + 28), 123);
    expect_chunk(MAX_FILE, CHUNK, last_index, 1, last_offset, CHUNK);
    expect_chunk(MAX_FILE + 1, CHUNK, 0, 0, 0, 0);
    expect_chunk(UINT64_MAX, CHUNK, 0, 0, 0, 0);
    expect_chunk(100, 0, 0, 0, 0, 0);
    expect_chunk(100, CHUNK - 1, 0, 0, 0, 0);
    expect_chunk(100, CHUNK, UINT64_MAX, 0, 0, 0);

    length = UINT32_C(0xA5A5A5A5);
    CHECK(fm_chunk_range(1, CHUNK, 0, NULL, &length) == 0);
    CHECK(length == UINT32_C(0xA5A5A5A5));
    offset = UINT64_C(0xA5A5A5A5A5A5A5A5);
    CHECK(fm_chunk_range(1, CHUNK, 0, &offset, NULL) == 0);
    CHECK(offset == UINT64_C(0xA5A5A5A5A5A5A5A5));
    ++chunk_explicit_cases;
}

static void fuzz_chunks(void) {
    static const uint64_t edge_sizes[] = {
        0, 1, (uint64_t)CHUNK - 1, CHUNK, (uint64_t)CHUNK + 1,
        (uint64_t)CHUNK * 2, (uint64_t)CHUNK * 2 + 1,
        MAX_FILE - 1, MAX_FILE, MAX_FILE + 1, UINT64_MAX
    };
    uint64_t size, index, offset;
    uint32_t chunk, length;

    for (unsigned it = 0; it < CHUNK_FUZZ_CASES; ++it) {
        switch (it % 4) {
            case 0:
                size = random_u64() % (MAX_FILE + UINT64_C(2));
                break;
            case 1:
                size = random_u64();
                break;
            case 2:
                size = edge_sizes[random_u64() % (sizeof(edge_sizes) / sizeof(edge_sizes[0]))];
                break;
            default:
                size = random_u64() & (MAX_FILE + UINT64_C(7));
                break;
        }

        chunk = (it % 3 == 0) ? CHUNK : (uint32_t)random_u64();
        if (chunk == CHUNK && size <= MAX_FILE && size > 0 && (it & 1u)) {
            uint64_t count = size / CHUNK + (size % CHUNK != 0);
            index = random_u64() % (count + 1);
        } else if (it % 7 == 0) {
            index = UINT64_MAX;
        } else {
            index = random_u64();
        }

        offset = UINT64_C(0xA5A5A5A5A5A5A5A5);
        length = UINT32_C(0xA5A5A5A5);
        int got = fm_chunk_range(size, chunk, index, &offset, &length);
        CHECK(got == 0 || got == 1);
        if (!got) {
            CHECK(offset == UINT64_C(0xA5A5A5A5A5A5A5A5));
            CHECK(length == UINT32_C(0xA5A5A5A5));
            continue;
        }

        CHECK(chunk == CHUNK);
        CHECK(size > 0 && size <= MAX_FILE);
        uint64_t count = size / CHUNK + (size % CHUNK != 0);
        CHECK(index < count);
        CHECK(offset == 64 + index * ((uint64_t)CHUNK + 28));
        uint64_t remaining = size - index * CHUNK;
        uint32_t expected_length = (uint32_t)(remaining < CHUNK ? remaining : CHUNK);
        CHECK(length == expected_length);
        CHECK(length > 0 && length <= CHUNK);
        CHECK(offset >= 64);
        CHECK(offset <= 64 + (MAX_FILE / CHUNK - 1) * ((uint64_t)CHUNK + 28));
        ++chunk_fuzz_accepts;

        if (index + 1 < count) {
            uint64_t next_offset = 0;
            uint32_t next_length = 0;
            CHECK(fm_chunk_range(size, CHUNK, index + 1, &next_offset, &next_length) == 1);
            CHECK(next_offset > offset);
            CHECK(next_length > 0 && next_length <= CHUNK);
        }
    }
}

int main(void) {
    test_paths();
    fuzz_paths();
    test_headers();
    fuzz_headers();
    test_chunks();
    fuzz_chunks();

    printf("seed=0xC0FFEE20261203\n");
    printf("path_explicit_cases=%u path_fuzz_cases=%u path_fuzz_accepted=%u path_fuzz_rejected=%u\n",
           path_explicit_cases, PATH_FUZZ_CASES, path_fuzz_accepts,
           PATH_FUZZ_CASES - path_fuzz_accepts);
    printf("header_explicit_cases=%u header_fuzz_cases=%u header_fuzz_accepted=%u header_fuzz_rejected=%u\n",
           header_explicit_cases, HEADER_FUZZ_CASES, header_fuzz_accepts,
           HEADER_FUZZ_CASES - header_fuzz_accepts);
    printf("chunk_explicit_cases=%u chunk_fuzz_cases=%u chunk_fuzz_accepted=%u chunk_fuzz_rejected=%u\n",
           chunk_explicit_cases, CHUNK_FUZZ_CASES, chunk_fuzz_accepts,
           CHUNK_FUZZ_CASES - chunk_fuzz_accepts);
    puts("PASS");
    return 0;
}
