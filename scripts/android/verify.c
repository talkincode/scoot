#include <signal.h>
#include <stddef.h>
_Static_assert(SIGIO == 29, "SIGIO");
_Static_assert(sizeof(sigset_t) == 8,"mask");
_Static_assert(sizeof(struct sigaction) == 32,"size");
_Static_assert(offsetof(struct sigaction, sa_flags) == 0,"flags");
_Static_assert(offsetof(struct sigaction, sa_handler) == 8,"handler");
_Static_assert(offsetof(struct sigaction, sa_mask) == 16,"mask");
_Static_assert(offsetof(struct sigaction, sa_restorer) == 24,"restorer");
