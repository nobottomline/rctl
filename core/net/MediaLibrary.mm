#import "net/MediaLibrary.h"

#import <AVFoundation/AVFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <sqlite3.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <string>
#include <string_view>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#ifndef RCTL_MEDIA_ROOT
#define RCTL_MEDIA_ROOT "/var/mobile/Media"
#endif
#ifndef RCTL_GUEST_MEDIA_BOUNDARY_ROOT
#define RCTL_GUEST_MEDIA_BOUNDARY_ROOT "/var/mobile"
#endif
#ifndef RCTL_MEDIA_CACHE_ROOT
#define RCTL_MEDIA_CACHE_ROOT "/var/mobile/Library/Caches/com.greatlove.rctl/media"
#endif

static constexpr size_t kMaxCachedThumbnails = 512;
static constexpr size_t kPruneThumbnailsTo = 384;

static NSString *device_media_root(void) {
    static NSString *root;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ root = [NSString stringWithUTF8String:RCTL_MEDIA_ROOT]; });
    return root;
}

static NSString *dcim_root(void) {
    static NSString *dcim;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dcim = [device_media_root() stringByAppendingPathComponent:@"DCIM"]; });
    return dcim;
}

static NSString *photos_database(void) {
    static NSString *db;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ db = [device_media_root() stringByAppendingPathComponent:@"PhotoData/Photos.sqlite"]; });
    return db;
}

static NSString *thumb_root(void) {
    static NSString *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSString stringWithUTF8String:RCTL_MEDIA_CACHE_ROOT]; });
    return cache;
}

static dispatch_queue_t g_media_queue;
static NSArray<NSDictionary *> *g_assets;
static NSDictionary<NSString *, NSDictionary *> *g_assets_by_id;
static NSDictionary<NSString *, NSString *> *g_delete_uuid_by_id;
// Parallel fast-filter metadata aligned 1:1 with g_assets (ASCII-lowercased
// filenames + video flag) so /v1/media filtering avoids per-asset ICU calls.
struct AssetFilterMeta {
    std::string lower_name;
    bool is_video = false;
    bool ascii_only = true;
};
static std::vector<AssetFilterMeta> g_asset_meta;
static NSTimeInterval g_scanned_at;
static NSString *g_delete_id;
static NSString *g_delete_token;
static NSTimeInterval g_delete_expires;
static std::atomic<rctl_media_delete_callback> g_delete_callback{nullptr};

static dispatch_queue_t media_queue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ g_media_queue = dispatch_queue_create("com.greatlove.rctl.media", DISPATCH_QUEUE_SERIAL); });
    return g_media_queue;
}

static NSString *query_value(const char *query, const char *wanted) {
    if (!query || !*query || !wanted) return nil;
    const size_t wlen = strlen(wanted);
    const char *p = query;
    while (*p) {
        const char *amp = strchr(p, '&');
        const char *end = amp ? amp : p + strlen(p);
        const char *eq = static_cast<const char *>(memchr(p, '=', (size_t)(end - p)));
        const size_t klen = eq ? (size_t)(eq - p) : (size_t)(end - p);
        if (klen == wlen && memcmp(p, wanted, wlen) == 0) {
            if (!eq) return @"";
            const char *v = eq + 1;
            const size_t vlen = (size_t)(end - v);
            if (vlen == 0) return @"";
            NSString *raw = [[NSString alloc] initWithBytes:v length:vlen encoding:NSUTF8StringEncoding];
            if (!raw) return @"";
            if (!memchr(v, '%', vlen)) return raw;
            return [raw stringByRemovingPercentEncoding] ?: @"";
        }
        p = amp ? amp + 1 : end;
    }
    return nil;
}

static char *json_body(id object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
    if (!data) return strdup("{\"error\":\"json_failed\"}");
    char *out = (char *)malloc(data.length + 1);
    if (!out) return NULL;
    memcpy(out, data.bytes, data.length);
    out[data.length] = 0;
    return out;
}

static NSDictionary *json_request(const char *body, int body_len) {
    if (!body || body_len <= 0 || body_len > 4096) return nil;
    NSData *data = [NSData dataWithBytesNoCopy:(void *)body length:(NSUInteger)body_len freeWhenDone:NO];
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [value isKindOfClass:[NSDictionary class]] ? value : nil;
}

void rctl_media_set_delete_callback(rctl_media_delete_callback callback) {
    g_delete_callback.store(callback, std::memory_order_release);
}

static NSString *random_token(void) {
    static const char kHex[] = "0123456789abcdef";
    uint8_t bytes[16];
    arc4random_buf(bytes, sizeof(bytes));
    char hex[33];
    for (size_t i = 0; i < sizeof(bytes); ++i) {
        hex[i * 2] = kHex[bytes[i] >> 4];
        hex[i * 2 + 1] = kHex[bytes[i] & 0x0f];
    }
    hex[32] = '\0';
    return [NSString stringWithUTF8String:hex];
}

static BOOL constant_time_equal(NSString *a, NSString *b) {
    NSData *left = [a dataUsingEncoding:NSUTF8StringEncoding];
    NSData *right = [b dataUsingEncoding:NSUTF8StringEncoding];
    if (left.length != right.length || !left.length) return NO;
    const uint8_t *x = static_cast<const uint8_t *>(left.bytes);
    const uint8_t *y = static_cast<const uint8_t *>(right.bytes);
    uint8_t difference = 0;
    for (NSUInteger i = 0; i < left.length; i++) difference |= x[i] ^ y[i];
    return difference == 0;
}

static std::string asset_id_str(std::string_view path) {
    static const char kHex[] = "0123456789abcdef";
    uint64_t hash = 1469598103934665603ULL;
    for (unsigned char c : path) {
        hash ^= c;
        hash *= 1099511628211ULL;
    }
    char out[16];
    for (int i = 15; i >= 0; --i) {
        out[i] = kHex[hash & 0xf];
        hash >>= 4;
    }
    return std::string(out, 16);
}

// Photos stores a Live Photo as one logical ZASSET plus image/video resources
// with the same directory and filename stem. The DCIM fallback must not publish
// those resources as separate assets.
static std::string logical_asset_key_str(std::string_view path) {
    if (path.empty()) return {};
    size_t slash = path.rfind('/');
    size_t dot = path.rfind('.');
    size_t stem_len = path.size();
    if (dot != std::string_view::npos && (slash == std::string_view::npos || dot > slash + 1)) {
        stem_len = dot;
    }
    std::string out;
    out.resize(stem_len);
    for (size_t i = 0; i < stem_len; ++i) {
        unsigned char c = (unsigned char)path[i];
        out[i] = (c >= 'A' && c <= 'Z') ? (char)(c + ('a' - 'A')) : (char)c;
    }
    return out;
}

static const char *extension_of(std::string_view filename) {
    size_t slash = filename.rfind('/');
    size_t dot = filename.rfind('.');
    if (dot == std::string_view::npos || dot + 1 >= filename.size()) return "";
    if (slash != std::string_view::npos && dot <= slash + 1) return "";
    return filename.data() + dot + 1;
}

static NSString *media_kind_c(const char *ext) {
    if (!ext || !*ext) return nil;
    char low[8];
    size_t i = 0;
    for (; ext[i] && i < sizeof(low) - 1; ++i) {
        unsigned char c = (unsigned char)ext[i];
        low[i] = (c >= 'A' && c <= 'Z') ? (char)(c + ('a' - 'A')) : (char)c;
    }
    if (ext[i]) return nil;
    low[i] = '\0';
    if (!strcmp(low, "jpg") || !strcmp(low, "jpeg") || !strcmp(low, "heic") ||
        !strcmp(low, "heif") || !strcmp(low, "png") || !strcmp(low, "gif") ||
        !strcmp(low, "tif") || !strcmp(low, "tiff") || !strcmp(low, "dng")) {
        return @"photo";
    }
    if (!strcmp(low, "mov") || !strcmp(low, "mp4") || !strcmp(low, "m4v") || !strcmp(low, "3gp")) {
        return @"video";
    }
    return nil;
}

static bool is_gif_ext(const char *ext) {
    return ext && (ext[0] == 'g' || ext[0] == 'G') &&
           (ext[1] == 'i' || ext[1] == 'I') &&
           (ext[2] == 'f' || ext[2] == 'F') && ext[3] == '\0';
}

static BOOL path_is_inside_media_root(NSString *path) {
    static NSString *rootPrefix;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        rootPrefix = [device_media_root().stringByStandardizingPath stringByAppendingString:@"/"];
    });
    return [path.stringByStandardizingPath hasPrefix:rootPrefix];
}

struct MediaIndexState {
    std::string root_std;
    std::string root_prefix;
    std::unordered_map<std::string, std::string> dir_cache; // relative dir -> canonical dir ("" if invalid)
    std::unordered_set<std::string> known_paths;
    std::unordered_set<std::string> known_logical;
    std::unordered_set<std::string> seen_ids;
    std::unordered_map<std::string, NSMutableDictionary *> visible_logical;
};

static const std::string &resolve_relative_dir(MediaIndexState &st, const char *rel_dir) {
    if (!rel_dir || rel_dir[0] == '\0') return st.root_std;
    auto it = st.dir_cache.find(rel_dir);
    if (it != st.dir_cache.end()) return it->second;

    std::string resolved_str;
    @autoreleasepool {
        NSString *dirNS = [NSString stringWithUTF8String:rel_dir];
        if (dirNS.length) {
            NSString *joined = [device_media_root() stringByAppendingPathComponent:dirNS];
            NSString *canon = joined.stringByResolvingSymlinksInPath.stringByStandardizingPath;
            const char *cstr = canon.fileSystemRepresentation;
            if (cstr) {
                std::string_view sv(cstr);
                if (sv == st.root_std ||
                    (sv.size() > st.root_prefix.size() &&
                     sv.compare(0, st.root_prefix.size(), st.root_prefix) == 0)) {
                    resolved_str.assign(sv);
                }
            }
        }
    }
    auto ins = st.dir_cache.emplace(rel_dir, std::move(resolved_str));
    return ins.first->second;
}

static bool simple_filename(const char *name) {
    if (!name || !*name) return false;
    if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) return false;
    return strchr(name, '/') == nullptr;
}

static NSMutableDictionary *make_asset_fast(const std::string &resolved, const char *name_c,
                                            NSString *kind, long long created_sec,
                                            const struct stat &info,
                                            int64_t width, int64_t height, double duration,
                                            NSString **outID) {
    std::string id_s = asset_id_str(resolved);
    NSString *idNS = [NSString stringWithUTF8String:id_s.c_str()];
    NSString *pathNS = [NSString stringWithUTF8String:resolved.c_str()];
    NSString *nameNS = (name_c && *name_c) ? [NSString stringWithUTF8String:name_c] : pathNS.lastPathComponent;
    if (!idNS || !pathNS) return nil;
    if (!nameNS.length) nameNS = @"media";
    NSMutableDictionary *asset = [NSMutableDictionary dictionaryWithCapacity:10];
    asset[@"id"] = idNS;
    asset[@"name"] = nameNS;
    asset[@"path"] = pathNS;
    asset[@"type"] = kind;
    asset[@"size"] = @((unsigned long long)info.st_size);
    asset[@"created"] = @(created_sec);
    if (width > 0) asset[@"width"] = @(width);
    if (height > 0) asset[@"height"] = @(height);
    if (duration > 0) asset[@"duration"] = @(duration);
    if ([kind isEqualToString:@"photo"] && is_gif_ext(extension_of(resolved))) {
        asset[@"animated"] = @YES;
    }
    if (outID) *outID = idNS;
    return asset;
}

static BOOL load_photos_database(MediaIndexState &st,
                                 NSMutableArray *assets,
                                 NSMutableDictionary *byID,
                                 NSMutableDictionary *deleteUUIDs) {
    sqlite3 *database = NULL;
    if (sqlite3_open_v2(photos_database().fileSystemRepresentation, &database,
                        SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, NULL) != SQLITE_OK) {
        if (database) sqlite3_close(database);
        return NO;
    }
    sqlite3_busy_timeout(database, 250);
    const char *sql =
        "SELECT ZDIRECTORY,ZFILENAME,ZKIND,ZDATECREATED,ZADDEDDATE,ZWIDTH,ZHEIGHT,ZDURATION,"
        "IFNULL(ZTRASHEDSTATE,0),IFNULL(ZHIDDEN,0),IFNULL(ZVISIBILITYSTATE,0),ZUUID "
        "FROM ZASSET WHERE ZDIRECTORY IS NOT NULL AND ZFILENAME IS NOT NULL";
    const char *sqlWithoutUUID =
        "SELECT ZDIRECTORY,ZFILENAME,ZKIND,ZDATECREATED,ZADDEDDATE,ZWIDTH,ZHEIGHT,ZDURATION,"
        "IFNULL(ZTRASHEDSTATE,0),IFNULL(ZHIDDEN,0),IFNULL(ZVISIBILITYSTATE,0),NULL "
        "FROM ZASSET WHERE ZDIRECTORY IS NOT NULL AND ZFILENAME IS NOT NULL";
    sqlite3_stmt *statement = NULL;
    BOOL complete = NO;
    int prepared = sqlite3_prepare_v2(database, sql, -1, &statement, NULL);
    if (prepared != SQLITE_OK) {
        if (statement) sqlite3_finalize(statement);
        statement = NULL;
        prepared = sqlite3_prepare_v2(database, sqlWithoutUUID, -1, &statement, NULL);
    }
    if (prepared == SQLITE_OK) {
        int step = SQLITE_ROW;
        std::string full_path;
        full_path.reserve(256);
        while ((step = sqlite3_step(statement)) == SQLITE_ROW) {
            const char *directoryBytes = (const char *)sqlite3_column_text(statement, 0);
            const char *filenameBytes = (const char *)sqlite3_column_text(statement, 1);
            if (!directoryBytes || !filenameBytes) continue;

            const bool hidden_or_trashed =
                sqlite3_column_int(statement, 8) != 0 ||
                sqlite3_column_int(statement, 9) != 0 ||
                sqlite3_column_int(statement, 10) != 0;

            bool inside = false;
            struct stat info = {};
            bool regular_file = false;

            if (simple_filename(filenameBytes)) {
                const std::string &resolved_dir = resolve_relative_dir(st, directoryBytes);
                if (!resolved_dir.empty()) {
                    full_path.assign(resolved_dir);
                    full_path.push_back('/');
                    full_path.append(filenameBytes);
                    if (lstat(full_path.c_str(), &info) == 0) {
                        if (S_ISLNK(info.st_mode)) {
                            @autoreleasepool {
                                NSString *rawNS = [NSString stringWithUTF8String:full_path.c_str()];
                                NSString *canonNS = rawNS ? rawNS.stringByResolvingSymlinksInPath.stringByStandardizingPath : nil;
                                const char *rstr = canonNS ? canonNS.fileSystemRepresentation : nullptr;
                                if (rstr && std::string_view(rstr).compare(0, st.root_prefix.size(), st.root_prefix) == 0) {
                                    full_path.assign(rstr);
                                    inside = true;
                                }
                            }
                        } else {
                            inside = true;
                            if (!hidden_or_trashed) regular_file = S_ISREG(info.st_mode);
                        }
                    } else {
                        inside = true;
                    }
                }
            } else {
                @autoreleasepool {
                    NSString *directory = [NSString stringWithUTF8String:directoryBytes];
                    NSString *filename = [NSString stringWithUTF8String:filenameBytes];
                    if (directory && filename) {
                        NSString *rawPath = [[device_media_root() stringByAppendingPathComponent:directory]
                                             stringByAppendingPathComponent:filename];
                        NSString *resolvedNS = rawPath.stringByResolvingSymlinksInPath.stringByStandardizingPath;
                        const char *rstr = resolvedNS.fileSystemRepresentation;
                        if (rstr && std::string_view(rstr).compare(0, st.root_prefix.size(), st.root_prefix) == 0) {
                            full_path.assign(rstr);
                            inside = true;
                            if (!hidden_or_trashed) {
                                regular_file = (lstat(rawPath.fileSystemRepresentation, &info) == 0 &&
                                                S_ISREG(info.st_mode) && !S_ISLNK(info.st_mode));
                            }
                        }
                    }
                }
            }

            if (inside) {
                st.known_paths.insert(full_path);
                std::string logicalKey = logical_asset_key_str(full_path);
                if (!logicalKey.empty()) st.known_logical.insert(logicalKey);
                if (hidden_or_trashed || !regular_file) continue;

                NSString *kind = sqlite3_column_int(statement, 2) == 1
                    ? @"video" : media_kind_c(extension_of(filenameBytes));
                if (!kind) kind = @"photo";
                double timestamp = sqlite3_column_type(statement, 3) == SQLITE_NULL
                    ? sqlite3_column_double(statement, 4) : sqlite3_column_double(statement, 3);
                long long created_sec = (long long)(timestamp + NSTimeIntervalSince1970);
                int64_t width = sqlite3_column_int64(statement, 5);
                int64_t height = sqlite3_column_int64(statement, 6);
                double duration = sqlite3_column_double(statement, 7);

                std::string id_s = asset_id_str(full_path);
                if (!st.seen_ids.insert(id_s).second) continue;

                NSString *idNS = nil;
                NSMutableDictionary *asset = make_asset_fast(full_path, filenameBytes, kind,
                                                             created_sec, info, width, height,
                                                             duration, &idNS);
                if (asset && idNS) {
                    const char *uuidBytes = (const char *)sqlite3_column_text(statement, 11);
                    if (uuidBytes && *uuidBytes) {
                        NSString *uuid = [NSString stringWithUTF8String:uuidBytes];
                        if (uuid.length) {
                            asset[@"deletable"] = @YES;
                            deleteUUIDs[idNS] = uuid;
                        }
                    }
                    [assets addObject:asset];
                    byID[idNS] = asset;
                    if (!logicalKey.empty()) st.visible_logical[std::move(logicalKey)] = asset;
                }
            }
        }
        complete = step == SQLITE_DONE;
    }
    if (statement) sqlite3_finalize(statement);
    sqlite3_close(database);
    return complete;
}

static void scan_dcim_dir(const std::string &dir_path, MediaIndexState &st,
                          NSMutableArray *assets, NSMutableDictionary *byID, int depth) {
    if (depth > 16) return;
    DIR *d = opendir(dir_path.c_str());
    if (!d) return;
    std::string child_path;
    child_path.reserve(dir_path.size() + 64);
    struct dirent *entry;
    while ((entry = readdir(d)) != NULL) {
        const char *name = entry->d_name;
        if (name[0] == '.') continue; // matches NSDirectoryEnumerationSkipsHiddenFiles
        child_path.assign(dir_path);
        child_path.push_back('/');
        child_path.append(name);

        if (entry->d_type == DT_LNK) continue;
        if (entry->d_type == DT_DIR) {
            scan_dcim_dir(child_path, st, assets, byID, depth + 1);
            continue;
        }
        if (entry->d_type == DT_UNKNOWN) {
            struct stat st_entry = {};
            if (lstat(child_path.c_str(), &st_entry) != 0 || S_ISLNK(st_entry.st_mode)) continue;
            if (S_ISDIR(st_entry.st_mode)) {
                scan_dcim_dir(child_path, st, assets, byID, depth + 1);
                continue;
            }
            if (!S_ISREG(st_entry.st_mode)) continue;
        } else if (entry->d_type != DT_REG) {
            continue;
        }

        // Fast skip for already-indexed Photos.sqlite files (zero stat/ObjC work).
        if (st.known_paths.count(child_path)) continue;

        NSString *kind = media_kind_c(extension_of(name));
        if (!kind) continue;

        std::string logicalKey = logical_asset_key_str(child_path);
        const bool is_known_logical = !logicalKey.empty() && st.known_logical.count(logicalKey) != 0;
        if (is_known_logical) {
            auto owner_it = st.visible_logical.find(logicalKey);
            if (owner_it == st.visible_logical.end()) continue;
            NSMutableDictionary *owner = owner_it->second;
            if (![kind isEqualToString:@"video"] || ![owner[@"type"] isEqualToString:@"photo"] || owner[@"motion_path"]) {
                continue;
            }
            struct stat info = {};
            if (lstat(child_path.c_str(), &info) != 0 || !S_ISREG(info.st_mode) || S_ISLNK(info.st_mode)) continue;
            owner[@"live"] = @YES;
            owner[@"motion_path"] = [NSString stringWithUTF8String:child_path.c_str()];
            owner[@"motion_name"] = [NSString stringWithUTF8String:name];
            owner[@"motion_size"] = @((unsigned long long)info.st_size);
            continue;
        }

        struct stat info = {};
        if (lstat(child_path.c_str(), &info) != 0 || !S_ISREG(info.st_mode) || S_ISLNK(info.st_mode)) continue;
        std::string id_s = asset_id_str(child_path);
        if (!st.seen_ids.insert(id_s).second) continue;

        long long created_sec = (long long)(info.st_birthtimespec.tv_sec > 0
                                            ? info.st_birthtimespec.tv_sec
                                            : info.st_mtimespec.tv_sec);
        NSString *idNS = nil;
        NSMutableDictionary *asset = make_asset_fast(child_path, name, kind, created_sec,
                                                     info, 0, 0, 0, &idNS);
        if (asset && idNS) {
            [assets addObject:asset];
            byID[idNS] = asset;
        }
    }
    closedir(d);
}

static void load_dcim_fallback(MediaIndexState &st, NSMutableArray *assets, NSMutableDictionary *byID) {
    NSString *resolvedDcim = dcim_root().stringByResolvingSymlinksInPath.stringByStandardizingPath;
    const char *cstr = resolvedDcim.fileSystemRepresentation;
    if (!cstr) return;
    std::string dcim_str(cstr);
    if (dcim_str.compare(0, st.root_prefix.size(), st.root_prefix) != 0) return;
    scan_dcim_dir(dcim_str, st, assets, byID, 0);
}

static void rebuild_assets(void) {
    @autoreleasepool {
        MediaIndexState st;
        NSString *resolvedRootNS = device_media_root().stringByResolvingSymlinksInPath.stringByStandardizingPath;
        if (resolvedRootNS.fileSystemRepresentation) {
            st.root_std = resolvedRootNS.fileSystemRepresentation;
            st.root_prefix = st.root_std + "/";
        }
        NSMutableArray *assets = [NSMutableArray array];
        NSMutableDictionary *byID = [NSMutableDictionary dictionary];
        NSMutableDictionary *deleteUUIDs = [NSMutableDictionary dictionary];
        BOOL indexed = load_photos_database(st, assets, byID, deleteUUIDs);
        if (indexed) load_dcim_fallback(st, assets, byID);
        [assets sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            long long ca = [a[@"created"] longLongValue];
            long long cb = [b[@"created"] longLongValue];
            if (cb != ca) return cb > ca ? NSOrderedDescending : NSOrderedAscending;
            return [a[@"path"] compare:b[@"path"]];
        }];
        g_assets = [assets copy];
        g_assets_by_id = [byID copy];
        g_delete_uuid_by_id = [deleteUUIDs copy];
        g_asset_meta.clear();
        g_asset_meta.reserve(g_assets.count);
        for (NSDictionary *asset in g_assets) {
            AssetFilterMeta meta;
            NSString *type = asset[@"type"];
            meta.is_video = [type isEqualToString:@"video"];
            NSString *name = asset[@"name"];
            const char *utf8 = name ? name.UTF8String : "";
            size_t nlen = utf8 ? strlen(utf8) : 0;
            meta.lower_name.resize(nlen);
            for (size_t i = 0; i < nlen; ++i) {
                unsigned char c = (unsigned char)utf8[i];
                if (c >= 0x80) meta.ascii_only = false;
                meta.lower_name[i] = (c >= 'A' && c <= 'Z') ? (char)(c + ('a' - 'A')) : (char)c;
            }
            g_asset_meta.push_back(std::move(meta));
        }
        g_scanned_at = [NSDate timeIntervalSinceReferenceDate];
    }
}

static void ensure_assets(BOOL force) {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (force || !g_assets || now - g_scanned_at > 15.0) rebuild_assets();
}

static NSDictionary *lookup_asset(NSString *identifier) {
    if (!identifier.length) return nil;
    ensure_assets(NO);
    NSDictionary *asset = g_assets_by_id[identifier];
    NSString *path = [asset[@"path"] isKindOfClass:[NSString class]] ? asset[@"path"] : nil;
    if (!path || !path_is_inside_media_root(path) || access(path.fileSystemRepresentation, F_OK) != 0) return nil;
    return asset;
}

static CGImageRef video_frame(NSString *path, CGFloat maxPixel) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @NO}];
    AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    generator.appliesPreferredTrackTransform = YES;
    generator.maximumSize = CGSizeMake(maxPixel, maxPixel);
    NSError *error = nil;
    CGImageRef image = [generator copyCGImageAtTime:kCMTimeZero actualTime:NULL error:&error];
    if (!image) {
        static unsigned failures = 0;
        if (failures++ < 10) {
            NSError *underlying = error.userInfo[NSUnderlyingErrorKey];
            NSLog(@"[rctl-media] video thumbnail failed %@:%ld underlying %@:%ld",
                  error.domain, (long)error.code, underlying.domain, (long)underlying.code);
        }
    }
    return image;
}

static CGImageRef photo_frame(NSString *path, NSInteger maxPixel) {
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!source) return NULL;
    NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxPixel),
        (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
    };
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    return image;
}

static NSData *read_thumbnail_file(int directory, const char *name) {
    int fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return nil;
    struct stat before = {}, after = {};
    NSData *result = nil;
    if (fstat(fd, &before) == 0 && S_ISREG(before.st_mode) &&
        before.st_size > 0 && before.st_size <= 8 * 1024 * 1024) {
        NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)before.st_size];
        size_t offset = 0;
        while (offset < data.length) {
            ssize_t count = read(fd, (uint8_t *)data.mutableBytes + offset, data.length - offset);
            if (count < 0 && errno == EINTR) continue;
            if (count <= 0) break;
            offset += (size_t)count;
        }
        if (offset == data.length && fstat(fd, &after) == 0 && before.st_size == after.st_size &&
            before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec &&
            before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec) result = data;
    }
    close(fd);
    return result;
}

// Resolve only the derivative directory of an already-visible, local asset.
// Never enumerate Photos caches globally or follow aliases into other assets.
static NSData *photos_video_thumbnail(NSString *path) {
    NSString *root = device_media_root().stringByResolvingSymlinksInPath.stringByStandardizingPath;
    NSString *prefix = [root stringByAppendingString:@"/"];
    if (![path hasPrefix:prefix]) return nil;
    NSString *relative = [path substringFromIndex:prefix.length];
    NSArray *parts = [[@"PhotoData/Thumbnails/V2" stringByAppendingPathComponent:relative] pathComponents];
    int fd = open(root.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return nil;
    for (NSString *part in parts) {
        int next = -1;
        if (part.length && ![part isEqualToString:@"."] && ![part isEqualToString:@".."] &&
            ![part containsString:@"/"])
            next = openat(fd, part.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        close(fd);
        if (next < 0) return nil;
        fd = next;
    }
    DIR *directory = fdopendir(fd);
    if (!directory) { close(fd); return nil; }
    NSData *best = nil;
    uint64_t bestPixels = 0;
    unsigned count = 0;
    struct dirent *entry;
    while ((entry = readdir(directory))) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        if (++count > 32) { best = nil; break; }
        @autoreleasepool {
            NSData *data = read_thumbnail_file(dirfd(directory), entry->d_name);
            if (!data) continue;
            CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data,
                (__bridge CFDictionaryRef)@{(id)kCGImageSourceShouldCache: @NO});
            if (!source) continue;
            NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
            CFRelease(source);
            NSInteger width = [properties[(id)kCGImagePropertyPixelWidth] integerValue];
            NSInteger height = [properties[(id)kCGImagePropertyPixelHeight] integerValue];
            if (width <= 0 || height <= 0 || width > 4096 || height > 4096) continue;
            uint64_t pixels = (uint64_t)width * (uint64_t)height;
            if (pixels > bestPixels) { best = data; bestPixels = pixels; }
        }
    }
    closedir(directory);
    return best;
}

static CGImageRef cached_video_frame(NSData *data, NSInteger maxPixel) {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return NULL;
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)@{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(maxPixel),
        (id)kCGImageSourceShouldCacheImmediately: @YES,
    });
    CFRelease(source);
    return image;
}

static void prune_thumbnail_cache_if_needed(const char *dir_path) {
    DIR *d = opendir(dir_path);
    if (!d) return;
    std::vector<std::pair<time_t, std::string>> entries;
    struct dirent *e;
    while ((e = readdir(d)) != NULL) {
        if (e->d_name[0] == '.') continue;
        struct stat st = {};
        if (fstatat(dirfd(d), e->d_name, &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISREG(st.st_mode)) {
            entries.emplace_back(st.st_mtimespec.tv_sec, e->d_name);
        }
    }
    if (entries.size() > kMaxCachedThumbnails) {
        size_t remove_count = entries.size() - kPruneThumbnailsTo;
        std::nth_element(entries.begin(), entries.begin() + remove_count, entries.end(),
                         [](const auto &a, const auto &b) { return a.first < b.first; });
        for (size_t i = 0; i < remove_count; ++i) {
            unlinkat(dirfd(d), entries[i].second.c_str(), 0);
        }
    }
    closedir(d);
}

static BOOL write_private_file(NSData *data, NSString *dest) {
    const char *dest_c = dest.fileSystemRepresentation;
    if (!dest_c || !data.length) return NO;
    char *tmp = strdup([[dest stringByAppendingString:@".XXXXXX"] fileSystemRepresentation]);
    if (!tmp) return NO;
    int fd = mkstemp(tmp);
    if (fd < 0) { free(tmp); return NO; }
    BOOL ok = fchmod(fd, 0600) == 0;
    size_t off = 0;
    while (ok && off < data.length) {
        ssize_t n = write(fd, static_cast<const char *>(data.bytes) + off, data.length - off);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { ok = NO; break; }
        off += (size_t)n;
    }
    if (close(fd) != 0) ok = NO;
    if (ok) ok = rename(tmp, dest_c) == 0;
    if (!ok) unlink(tmp);
    free(tmp);
    return ok;
}

static NSString *rendered_path(NSDictionary *asset, NSInteger maxPixel, double quality,
                               NSString *tag, NSData **outFreshData, int *outCachedFd) {
    if (outFreshData) *outFreshData = nil;
    if (outCachedFd) *outCachedFd = -1;
    NSString *path = asset[@"path"];
    struct stat st = {};
    if (stat(path.fileSystemRepresentation, &st) != 0) return nil;
    long long stamp = (long long)st.st_mtimespec.tv_sec;
    BOOL video = [asset[@"type"] isEqualToString:@"video"];
    NSData *thumbnail = video ? photos_video_thumbnail(path) : nil;
    char sourceTag[66];
    sourceTag[0] = '\0';
    if (thumbnail) {
        static const char kHex[] = "0123456789abcdef";
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(thumbnail.bytes, (CC_LONG)thumbnail.length, digest);
        sourceTag[0] = '-';
        for (size_t i = 0; i < CC_SHA256_DIGEST_LENGTH; ++i) {
            sourceTag[1 + i * 2] = kHex[digest[i] >> 4];
            sourceTag[1 + i * 2 + 1] = kHex[digest[i] & 0x0f];
        }
        sourceTag[65] = '\0';
    }
    // Photos can replace its poster without modifying the original video.
    NSString *out = [thumb_root() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%@-%lld-%@%s.jpg", asset[@"id"], stamp, tag, sourceTag]];
    // Open directly instead of access()+reopen so concurrent cache eviction
    // cannot unlink the file before the caller reads it.
    int cached_fd = open(out.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (cached_fd >= 0) {
        struct stat cst = {};
        if (fstat(cached_fd, &cst) == 0 && S_ISREG(cst.st_mode) &&
            cst.st_size > 0 && cst.st_size <= 8 * 1024 * 1024) {
            if (outCachedFd) {
                *outCachedFd = cached_fd;
            } else {
                close(cached_fd);
            }
            return out;
        }
        close(cached_fd);
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:thumb_root() withIntermediateDirectories:YES
                                                attributes:@{NSFilePosixPermissions: @0700} error:nil];
    CGImageRef image = thumbnail ? cached_video_frame(thumbnail, maxPixel) : NULL;
    if (!image) image = video ? video_frame(path, maxPixel) : photo_frame(path, maxPixel);
    if (!image) return nil;
    NSMutableData *jpeg = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)jpeg, CFSTR("public.jpeg"), 1, NULL);
    if (dest) {
        CGImageDestinationAddImage(dest, image, (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(quality)});
        CGImageDestinationFinalize(dest);
        CFRelease(dest);
    }
    CGImageRelease(image);
    if (!jpeg.length || !write_private_file(jpeg, out)) return nil;
    prune_thumbnail_cache_if_needed(thumb_root().fileSystemRepresentation);
    if (outFreshData) *outFreshData = jpeg;
    return out;
}

static char *copy_jpeg_bytes(NSData *data, int *status, int *out_len, const char **out_ctype) {
    if (!data.length || data.length > 8 * 1024 * 1024) {
        *status = 500;
        return strdup("{\"error\":\"thumbnail_failed\"}");
    }
    char *out = (char *)malloc(data.length);
    if (!out) {
        *status = 500;
        return strdup("{\"error\":\"out_of_memory\"}");
    }
    memcpy(out, data.bytes, data.length);
    *out_len = (int)data.length;
    *out_ctype = "image/jpeg";
    return out;
}

static char *read_binary_fd(int fd, int *status, int *out_len, const char **out_ctype) {
    struct stat st = {};
    if (fd < 0 || fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) ||
        st.st_size <= 0 || st.st_size > 8 * 1024 * 1024) {
        if (fd >= 0) close(fd);
        *status = 500;
        return strdup("{\"error\":\"thumbnail_failed\"}");
    }
    size_t want = (size_t)st.st_size;
    char *out = (char *)malloc(want);
    if (!out) {
        close(fd);
        *status = 500;
        return strdup("{\"error\":\"out_of_memory\"}");
    }
    size_t off = 0;
    while (off < want) {
        ssize_t n = read(fd, out + off, want - off);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        off += (size_t)n;
    }
    close(fd);
    if (off != want) {
        free(out);
        *status = 500;
        return strdup("{\"error\":\"thumbnail_failed\"}");
    }
    *out_len = (int)want;
    *out_ctype = "image/jpeg";
    return out;
}

char *rctl_media_handle(const char *path, const char *query, const char *body,
                        int body_len, int *status, int *out_len,
                        const char **out_ctype) {
    if (!path || strncmp(path, "/v1/media", 9) != 0) return NULL;
    if (!strcmp(path, "/v1/media_delete_token")) {
        __block NSString *token = nil;
        NSString *identifier = query_value(query, "id");
        dispatch_sync(media_queue(), ^{
            NSDictionary *asset = lookup_asset(identifier);
            if (!asset || !g_delete_uuid_by_id[identifier]) return;
            g_delete_id = [identifier copy];
            g_delete_token = random_token();
            g_delete_expires = [NSDate timeIntervalSinceReferenceDate] + 30.0;
            token = [g_delete_token copy];
        });
        if (!token) { *status = 404; return strdup("{\"error\":\"asset_not_deletable\"}"); }
        return json_body(@{@"token": token, @"expires_in": @30});
    }
    if (!strcmp(path, "/v1/media_delete")) {
        NSString *identifier = query_value(query, "id");
        NSString *token = json_request(body, body_len)[@"token"];
        if (![token isKindOfClass:[NSString class]]) token = nil;
        __block NSString *uuid = nil;
        dispatch_sync(media_queue(), ^{
            NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
            if (now <= g_delete_expires && [identifier isEqualToString:g_delete_id] &&
                constant_time_equal(token, g_delete_token)) {
                uuid = [g_delete_uuid_by_id[identifier] copy];
                g_delete_id = nil;
                g_delete_token = nil;
                g_delete_expires = 0;
            }
        });
        if (!uuid) { *status = 409; return strdup("{\"error\":\"invalid_or_expired_delete_token\"}"); }
        rctl_media_delete_callback callback = g_delete_callback.load(std::memory_order_acquire);
        if (!callback) { *status = 503; return strdup("{\"error\":\"photo_library_unavailable\"}"); }
        char *response = callback(uuid.UTF8String);
        if (!response) { *status = 503; return strdup("{\"error\":\"springboard_unavailable\"}"); }
        NSData *data = [NSData dataWithBytes:response length:strlen(response)];
        NSDictionary *result = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![result isKindOfClass:[NSDictionary class]]) {
            free(response);
            *status = 502;
            return strdup("{\"error\":\"invalid_photo_library_reply\"}");
        }
        if (![result[@"ok"] boolValue]) {
            *status = 409;
            return response;
        }
        dispatch_sync(media_queue(), ^{
            g_assets = nil;
            g_assets_by_id = nil;
            g_delete_uuid_by_id = nil;
            g_asset_meta.clear();
            g_scanned_at = 0;
        });
        return response;
    }
    if (!strcmp(path, "/v1/media")) {
        __block char *result = NULL;
        dispatch_sync(media_queue(), ^{
            @autoreleasepool {
                BOOL refresh = [query_value(query, "refresh") boolValue];
                ensure_assets(refresh);
                NSString *kind = query_value(query, "type") ?: @"all";
                NSString *search = query_value(query, "q") ?: @"";
                NSInteger cursor = MAX(0, [query_value(query, "cursor") integerValue]);
                NSInteger limit = [query_value(query, "limit") integerValue];
                if (limit <= 0) limit = 60;
                limit = MIN(limit, 100);

                const BOOL allKinds = [kind isEqualToString:@"all"];
                const BOOL hasSearch = search.length > 0;
                if (allKinds && !hasSearch) {
                    NSInteger total = (NSInteger)g_assets.count;
                    NSInteger end = MIN(total, cursor + limit);
                    NSArray *page = cursor < end ? [g_assets subarrayWithRange:NSMakeRange((NSUInteger)cursor, (NSUInteger)(end - cursor))] : @[];
                    result = json_body(@{@"items": page, @"total": @(total),
                                         @"next": end < total ? @(end) : [NSNull null]});
                    return;
                }

                // Single-pass filter + page windowing using parallel ASCII-lowercased
                // metadata (falls back to Foundation ICU search only on non-ASCII).
                const BOOL wantVideo = [kind isEqualToString:@"video"];
                const BOOL wantPhoto = [kind isEqualToString:@"photo"];
                std::string searchLower;
                bool searchASCII = true;
                if (hasSearch) {
                    const char *sutf8 = search.UTF8String;
                    size_t slen = sutf8 ? strlen(sutf8) : 0;
                    searchLower.resize(slen);
                    for (size_t i = 0; i < slen; ++i) {
                        unsigned char c = (unsigned char)sutf8[i];
                        if (c >= 0x80) searchASCII = false;
                        searchLower[i] = (c >= 'A' && c <= 'Z') ? (char)(c + ('a' - 'A')) : (char)c;
                    }
                }
                NSMutableArray *page = [NSMutableArray arrayWithCapacity:(NSUInteger)limit];
                NSInteger total = 0;
                const NSInteger pageEnd = cursor + limit;
                const NSUInteger count = g_assets.count;
                const bool useMeta = g_asset_meta.size() == count;
                for (NSUInteger idx = 0; idx < count; ++idx) {
                    if (useMeta) {
                        const AssetFilterMeta &meta = g_asset_meta[idx];
                        if (!allKinds) {
                            if (wantVideo && !meta.is_video) continue;
                            if (wantPhoto && meta.is_video) continue;
                            if (!wantVideo && !wantPhoto) continue;
                        }
                        if (hasSearch) {
                            if (searchASCII && meta.ascii_only) {
                                if (meta.lower_name.find(searchLower) == std::string::npos) continue;
                            } else {
                                NSString *name = g_assets[idx][@"name"];
                                if (!name || [name rangeOfString:search options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
                            }
                        }
                    } else {
                        NSDictionary *asset = g_assets[idx];
                        if (!allKinds && ![asset[@"type"] isEqualToString:kind]) continue;
                        if (hasSearch) {
                            NSString *name = asset[@"name"];
                            if (!name || [name rangeOfString:search options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
                        }
                    }
                    if (total >= cursor && total < pageEnd) [page addObject:g_assets[idx]];
                    total++;
                }
                NSInteger end = MIN(total, pageEnd);
                result = json_body(@{@"items": page, @"total": @(total),
                                     @"next": end < total ? @(end) : [NSNull null]});
            }
        });
        return result;
    }

    if (!strcmp(path, "/v1/media_asset") || !strcmp(path, "/v1/media_thumb") ||
        !strcmp(path, "/v1/media_preview")) {
        __block NSDictionary *asset = nil;
        __block NSString *rendered = nil;
        __block NSData *freshJPEG = nil;
        __block int cachedFd = -1;
        NSString *identifier = query_value(query, "id");
        BOOL preview = !strcmp(path, "/v1/media_preview");
        dispatch_sync(media_queue(), ^{
            @autoreleasepool {
                asset = [lookup_asset(identifier) copy];
                if (asset && strcmp(path, "/v1/media_asset")) {
                    NSData *generated = nil;
                    int fd = -1;
                    rendered = rendered_path(asset, preview ? 2048 : 640, preview ? 0.88 : 0.72,
                                             preview ? @"preview" : @"thumb", &generated, &fd);
                    freshJPEG = generated;
                    cachedFd = fd;
                }
            }
        });
        if (!asset) {
            if (cachedFd >= 0) close(cachedFd);
            *status = 404;
            return strdup("{\"error\":\"asset_not_found\"}");
        }
        if (!strcmp(path, "/v1/media_asset")) {
            if (cachedFd >= 0) close(cachedFd);
            return json_body(asset);
        }

        if (!rendered) {
            if (cachedFd >= 0) close(cachedFd);
            *status = 415;
            return strdup("{\"error\":\"thumbnail_unavailable\"}");
        }
        if (freshJPEG) {
            if (cachedFd >= 0) close(cachedFd);
            return copy_jpeg_bytes(freshJPEG, status, out_len, out_ctype);
        }
        return read_binary_fd(cachedFd, status, out_len, out_ctype);
    }

    *status = 404;
    return strdup("{\"error\":\"unknown_media_action\"}");
}

int rctl_media_guest_open(const char *identifier, const char *rendition) {
    if (!identifier || strlen(identifier) > 128 || !rendition) return -1;
    __block int result_fd = -1;
    dispatch_sync(media_queue(), ^{
        @autoreleasepool {
            NSDictionary *asset = lookup_asset(@(identifier));
            if (!asset) return;
            NSString *path = nil;
            if (!strcmp(rendition, "original")) path = [asset[@"path"] copy];
            else if (!strcmp(rendition, "motion")) path = [asset[@"motion_path"] copy];
            else if (!strcmp(rendition, "preview") || !strcmp(rendition, "thumb"))
                path = rendered_path(asset, !strcmp(rendition, "preview") ? 2048 : 640, 0.88, @(rendition), NULL, NULL);
            NSString *root = @RCTL_GUEST_MEDIA_BOUNDARY_ROOT;
            NSString *prefix = [root stringByAppendingString:@"/"];
            if (!path.length || ![path hasPrefix:prefix]) return;
            int dir = open(root.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            NSArray *parts = [[path substringFromIndex:prefix.length] componentsSeparatedByString:@"/"];
            for (NSUInteger i = 0; dir >= 0 && i < parts.count; ++i) {
                NSString *part = parts[i];
                if (!part.length || [part isEqualToString:@"."] || [part isEqualToString:@".."]) { close(dir); return; }
                int next = openat(dir, part.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (i + 1 < parts.count ? O_DIRECTORY : 0));
                close(dir); dir = next;
            }
            struct stat st = {};
            if (dir >= 0 && (fstat(dir, &st) || !S_ISREG(st.st_mode))) { close(dir); dir = -1; }
            result_fd = dir;
        }
    });
    return result_fd;
}

char *rctl_media_guest_name(const char *identifier) {
    if (!identifier || strlen(identifier) > 128) return NULL;
    __block NSString *name = nil;
    dispatch_sync(media_queue(), ^{ name = [lookup_asset(@(identifier))[@"name"] lastPathComponent]; });
    return name.length ? strdup(name.UTF8String) : NULL;
}

char *rctl_media_guest_uuid(const char *identifier) {
    if (!identifier || strlen(identifier) > 128) return NULL;
    __block NSString *uuid = nil;
    dispatch_sync(media_queue(), ^{ if (lookup_asset(@(identifier))) uuid = [g_delete_uuid_by_id[@(identifier)] copy]; });
    return uuid ? strdup(uuid.UTF8String) : NULL;
}

void rctl_media_guest_invalidate(void) {
    dispatch_sync(media_queue(), ^{ g_assets = nil; g_assets_by_id = nil; g_delete_uuid_by_id = nil; g_asset_meta.clear(); g_scanned_at = 0; });
}
