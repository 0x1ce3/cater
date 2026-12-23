/* Override the Zephyr FatFs defaults only for Cater's storage modules. */
#define FS_FATFS_WINDOW_ALIGNMENT 16
#undef FF_USE_MKFS
#define FF_USE_MKFS 1
#undef FF_CODE_PAGE
#define FF_CODE_PAGE 437
#undef FF_USE_LFN
#define FF_USE_LFN 3
#undef FF_LFN_UNICODE
#define FF_LFN_UNICODE 2
#undef FF_LFN_BUF
#define FF_LFN_BUF 765
#undef FF_SFN_BUF
#define FF_SFN_BUF 36
#undef FF_FS_EXFAT
#define FF_FS_EXFAT 1
#undef FF_FS_TINY
#define FF_FS_TINY 1
#undef FF_FS_NORTC
#define FF_FS_NORTC 1
#undef FF_FS_NOFSINFO
#define FF_FS_NOFSINFO 3
#undef FF_VOLUMES
#define FF_VOLUMES 10
