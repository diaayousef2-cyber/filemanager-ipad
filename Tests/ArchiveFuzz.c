#include <archive.h>
#include <archive_entry.h>
#include <stdint.h>
#include <stddef.h>

/* Exercise the actual read/decompression backend with bounded traversal.
 * The host build disables external helper processes, as does the iPad build.
 */
int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (!data || !size || size > 32768) return 0;
    struct archive *reader = archive_read_new();
    if (!reader) return 0;
    archive_read_support_filter_all(reader);
    archive_read_support_format_all(reader);
    if (archive_read_open_memory(reader, data, size) == ARCHIVE_OK) {
        struct archive_entry *entry = NULL;
        size_t total = 0;
        for (unsigned index = 0; index < 64; ++index) {
            int status = archive_read_next_header(reader, &entry);
            if (status != ARCHIVE_OK && status != ARCHIVE_WARN) break;
            if (!entry || archive_entry_size(entry) < 0 || archive_entry_size(entry) > 8 * 1024 * 1024) break;
            for (unsigned block = 0; block < 256; ++block) {
                const void *bytes = NULL;
                size_t count = 0;
                la_int64_t offset = 0;
                status = archive_read_data_block(reader, &bytes, &count, &offset);
                if (status == ARCHIVE_EOF) break;
                if (status != ARCHIVE_OK || count > 8 * 1024 * 1024 - total) goto done;
                total += count;
                if (total >= 8 * 1024 * 1024) goto done;
            }
        }
    }
done:
    archive_read_free(reader);
    return 0;
}
