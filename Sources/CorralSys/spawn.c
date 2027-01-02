#ifdef __linux__
#define _GNU_SOURCE
#include "CorralSys.h"

int corral_spawn_closefrom(posix_spawn_file_actions_t *files, int from) {
    return posix_spawn_file_actions_addclosefrom_np(files, from);
}
#endif
