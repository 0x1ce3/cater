/* Shared Linux integration entry points. Both executables use this table
 * to exercise the same guest ABI with different runtime linkage. */
#ifndef CATER_LINUX_PROBES_H
#define CATER_LINUX_PROBES_H

#include <string.h>

int test_threads(int (*dso_add)(int));
int test_futex(void);
int test_lifecycle(void);
int test_thread_mappings(void);
int test_udp_controls(const char *gateway);
int test_unix_dgram(void);
int test_unix_life(const char *image);
int unix_client(const char *closed_fd);
int test_eventfd(void);
int test_timerfd(void);
int test_epoll(void);
int test_epoll_wait(void);
int test_pselect(void);
int signal_after_exec(const char *keep, const char *drop);
int test_signalfd(void);
int test_signal_life(const char *image);
int test_signal_threads(void);
int timeout_receiver(const char *ready_fd);
int test_timeout(const char *image);
int group_after_exec(const char *ready, const char *release, const char *sid);
int test_groups(const char *image);
int test_waitid(void);
int test_job_signals(void);
int test_terminal(void);
int test_terminal_jobs(void);
int test_cpu_clocks(void);
int test_usage(void);
int test_child_usage(const char *image);
int usage_after_exec(void);
int test_vfork(void);
int test_vfork_orphan(void);
int test_spawn(const char *image);
int spawn_child(void);
int test_itimer(void);
int test_timers(void);
int test_cpu_timers(void);
int test_timer_life(const char *image);
int timer_after_exec(const char *number);
int test_cpu_sleep(void);
int test_vm_limits(void);
int test_vm_files(void);
int test_vm_race(void);
int test_vm_stack(void);
int test_vm_exec(const char *image);
int limits_exec(void);
int test_limits(const char *image);
int test_fd_limits(void);
int test_file_limits(int dynamic);
int test_task_limits(void);
int test_cpu_limits(void);
int test_vector_files(void);
int test_unix(void);
int test_local(void);
int test_rights(void);
int test_local_life(const char *image);
int test_received_exec(const char *keep, const char *drop);

static int run_probe(int argc, char **argv, const char *image, int (*dso_add)(int)) {
    if (argc == 4 && !strcmp(argv[1], "--signal-fd-exec")) return signal_after_exec(argv[2], argv[3]);
    if (argc == 4 && !strcmp(argv[1], "--received-exec")) return test_received_exec(argv[2], argv[3]);
    if (argc == 2 && !strcmp(argv[1], "--vm-limits")) return test_vm_limits();
    if (argc == 2 && !strcmp(argv[1], "--vm-files")) return test_vm_files();
    if (argc == 2 && !strcmp(argv[1], "--vm-race")) return test_vm_race();
    if (argc == 2 && !strcmp(argv[1], "--vm-stack")) return test_vm_stack();
    if (argc == 2 && !strcmp(argv[1], "--vm-exec")) return test_vm_exec(image);
    if (argc == 2 && !strcmp(argv[1], "--limits-exec")) return limits_exec();
    if (argc == 2 && !strcmp(argv[1], "--limits")) return test_limits(image);
    if (argc == 2 && !strcmp(argv[1], "--fd-limits")) return test_fd_limits();
    if (argc == 2 && !strcmp(argv[1], "--file-limits")) return test_file_limits(dso_add != NULL);
    if (argc == 2 && !strcmp(argv[1], "--task-limits")) return test_task_limits();
    if (argc == 2 && !strcmp(argv[1], "--cpu-limits")) return test_cpu_limits();
    if (argc == 2 && !strcmp(argv[1], "--vector-files")) return test_vector_files();
    if (argc == 2 && !strcmp(argv[1], "--local-life")) return test_local_life(image);
    if (argc == 2 && !strcmp(argv[1], "--unix-dgram")) return test_unix_dgram();
    if (argc == 2 && !strcmp(argv[1], "--unix-life")) return test_unix_life(image);
    if (argc == 3 && !strcmp(argv[1], "--unix-client")) return unix_client(argv[2]);
    if (argc == 2 && !strcmp(argv[1], "--eventfd")) return test_eventfd();
    if (argc == 2 && !strcmp(argv[1], "--timerfd")) return test_timerfd();
    if (argc == 2 && !strcmp(argv[1], "--epoll")) return test_epoll();
    if (argc == 2 && !strcmp(argv[1], "--epoll-wait")) return test_epoll_wait();
    if (argc == 2 && !strcmp(argv[1], "--pselect")) return test_pselect();
    if (argc == 2 && !strcmp(argv[1], "--signalfd")) return test_signalfd();
    if (argc == 2 && !strcmp(argv[1], "--signalfd-life")) return test_signal_life(image);
    if (argc == 2 && !strcmp(argv[1], "--signalfd-threads")) return test_signal_threads();
    if (argc == 3 && !strcmp(argv[1], "--timeout-receiver")) return timeout_receiver(argv[2]);
    if (argc == 2 && !strcmp(argv[1], "--timeout")) return test_timeout(image);
    if (argc == 5 && !strcmp(argv[1], "--group-exec")) return group_after_exec(argv[2], argv[3], argv[4]);
    if (argc == 2 && !strcmp(argv[1], "--groups")) return test_groups(image);
    if (argc == 2 && !strcmp(argv[1], "--waitid")) return test_waitid();
    if (argc == 2 && !strcmp(argv[1], "--job-signals")) return test_job_signals();
    if (argc == 2 && !strcmp(argv[1], "--terminal")) return test_terminal();
    if (argc == 2 && !strcmp(argv[1], "--terminal-jobs")) return test_terminal_jobs();
    if (argc == 2 && !strcmp(argv[1], "--cpu-clocks")) return test_cpu_clocks();
    if (argc == 2 && !strcmp(argv[1], "--usage")) return test_usage();
    if (argc == 2 && !strcmp(argv[1], "--child-usage")) return test_child_usage(image);
    if (argc == 2 && !strcmp(argv[1], "--usage-exec")) return usage_after_exec();
    if (argc == 2 && !strcmp(argv[1], "--vfork")) return test_vfork();
    if (argc == 2 && !strcmp(argv[1], "--vfork-orphan")) return test_vfork_orphan();
    if (argc == 2 && !strcmp(argv[1], "--spawn")) return test_spawn(image);
    if (argc == 2 && !strcmp(argv[1], "--spawn-child")) return spawn_child();
    if (argc == 2 && !strcmp(argv[1], "--itimer")) return test_itimer();
    if (argc == 2 && !strcmp(argv[1], "--timers")) return test_timers();
    if (argc == 2 && !strcmp(argv[1], "--cpu-timers")) return test_cpu_timers();
    if (argc == 3 && !strcmp(argv[1], "--timers-exec")) return timer_after_exec(argv[2]);
    if (argc == 2 && !strcmp(argv[1], "--timer-life")) return test_timer_life(image);
    if (argc == 2 && !strcmp(argv[1], "--cpu-sleep")) return test_cpu_sleep();
    if (argc == 2 && !strcmp(argv[1], "--unix")) return test_unix();
    if (argc == 2 && !strcmp(argv[1], "--local")) return test_local();
    if (argc == 2 && !strcmp(argv[1], "--rights")) return test_rights();
    if (argc == 3 && !strcmp(argv[1], "--udp")) return test_udp_controls(argv[2]);
    if (argc == 2 && !strcmp(argv[1], "--thread-mappings")) return test_thread_mappings();
    if (argc == 2 && !strcmp(argv[1], "--lifecycle")) return test_lifecycle();
    if (argc == 2 && !strcmp(argv[1], "--futex")) return test_futex();
    if (argc == 2 && !strcmp(argv[1], "--threads")) return test_threads(dso_add);
    return -1;
}

#endif
