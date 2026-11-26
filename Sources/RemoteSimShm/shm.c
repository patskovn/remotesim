#include "RemoteSimShm.h"

#include <errno.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>

int remotesim_shm_create(const char *name, unsigned long size) {
  int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
  if (fd < 0) {
    return -1;
  }
  if (ftruncate(fd, (off_t)size) != 0) {
    int saved = errno;
    close(fd);
    shm_unlink(name);
    errno = saved;
    return -1;
  }
  return fd;
}
