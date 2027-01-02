// A small C interface to 7-Zip's 7z and RAR readers, and its 7z writer.
// Part of Walnut's SevenZip.framework. Like 7-Zip itself: GNU LGPL 2.1 or later.
#ifndef WALNUT_SEVENZIP_H
#define WALNUT_SEVENZIP_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define W7Z_API __attribute__((visibility("default")))

enum {
  W7Z_OK = 0,
  W7Z_STOPPED,            // a callback asked to stop
  W7Z_NOT_ARCHIVE,        // can't be opened; also a wrong password for encrypted names
  W7Z_DAMAGED,
  W7Z_UNSUPPORTED,
  W7Z_WRONG_PASSWORD,
  W7Z_NO_MEMORY
};

enum { W7Z_FORMAT_7Z = 1, W7Z_FORMAT_RAR4, W7Z_FORMAT_RAR5 };

typedef struct {
  uint32_t index;
  const char *path;       // UTF-8
  const char *symlink;    // target, or NULL
  const char *hardlink;   // path of an earlier entry, or NULL
  int64_t size;           // -1 if unknown
  int64_t modified;       // seconds since 1970, or INT64_MIN
  uint32_t mode;          // Unix permissions, or 0 if unknown
  int is_directory;
  int is_special;         // device, pipe or socket
  int is_encrypted;
} w7z_entry;

// For reading. Every callback runs on the thread that called into the library.
typedef struct {
  void *context;
  int64_t (*read)(void *context, void *buffer, size_t size);          // bytes, 0 at the end, -1 on error
  int64_t (*seek)(void *context, int64_t offset, int whence);         // new position, or -1
  const char *(*password)(void *context);                             // UTF-8, or NULL to stop
  int (*begin)(void *context, const w7z_entry *entry, int *wants_data); // nonzero stops
  int (*write)(void *context, const void *data, size_t size);         // nonzero stops
  int (*finish)(void *context);                                       // nonzero stops
  int (*should_stop)(void *context);
} w7z_callbacks;

typedef struct {
  uint32_t index;         // the entry that failed; pass it to w7z_extract to go on from there
  int had_begun;          // begin() was called for it, but not finish()
  int encrypted;
} w7z_failure;

typedef struct w7z_archive w7z_archive;

// The callbacks are copied, and must stay usable until w7z_close.
W7Z_API w7z_archive *w7z_open(int format, const w7z_callbacks *callbacks, int *status);
W7Z_API uint32_t w7z_count(const w7z_archive *archive);
// Describes an entry without reading its data. Returns 1, or 0 for an entry to
// ignore, or -1 if it's damaged. Good until the next call. The target of a
// symlink can be "", because some formats keep it in the data.
W7Z_API int w7z_describe(w7z_archive *archive, uint32_t index, const w7z_entry **entry);
W7Z_API int w7z_extract(w7z_archive *archive, uint32_t first, w7z_failure *failure);
// Extracts only some entries. The indices must be in ascending order.
W7Z_API int w7z_extract_some(w7z_archive *archive, const uint32_t *indices, uint32_t count, w7z_failure *failure);
W7Z_API void w7z_close(w7z_archive *archive);
W7Z_API const char *w7z_version(void);

typedef struct {
  const char *path;       // UTF-8, with "/" between folders
  const char *symlink;    // target, or NULL
  int64_t size;
  int64_t modified;       // seconds since 1970
  uint32_t mode;          // Unix mode, including the file type
  int is_directory;
} w7z_item;

// For writing. Compression uses several threads, so callbacks can come from
// any of them, though never two at once, except for should_stop.
typedef struct {
  void *context;
  int (*describe)(void *context, uint32_t index, w7z_item *item);              // nonzero stops
  int64_t (*open_item)(void *context, uint32_t index);                         // a handle, or -1 to stop
  int64_t (*read_item)(void *context, int64_t handle, void *buffer, size_t size);
  void (*close_item)(void *context, int64_t handle);
  int64_t (*write)(void *context, const void *data, size_t size);              // bytes, or -1 to stop
  int64_t (*seek)(void *context, int64_t offset, int whence);
  int (*set_size)(void *context, int64_t size);
  int (*should_stop)(void *context);
} w7z_writer;

// Writes a 7z archive. Levels go from 1 (fast) to 7 (small). With a password it is encrypted with AES-256, and
// hide_names also encrypts the list of files. It uses fewer threads if they
// would need more than about half of memory_mb.
W7Z_API int w7z_create(const w7z_writer *writer, uint32_t count, const char *password, int hide_names, int level, int threads, uint32_t memory_mb);

#ifdef __cplusplus
}
#endif
#endif
