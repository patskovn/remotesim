#pragma once

/// Creates a new POSIX shared memory object readable and writable by this user only, sized to
/// `size` bytes, and returns its descriptor, or -1 with errno set. Swift cannot call the variadic
/// shm_open directly.
int remotesim_shm_create(const char *name, unsigned long size);
