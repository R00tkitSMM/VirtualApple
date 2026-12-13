
// clang -dynamiclib -o libentitlement_bypass libentitlement_bypass.m  -arch arm64e.x1 
// codesign --force --sign - --entitlements entitlement.xml library_injector  

// sudo -s
// export DYLD_SHARED_REGION=1
// ./library_injector libentitlement_bypass.dylib /System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/com.apple.Virtualization.VirtualMachine.xpc


#import <xpc/xpc.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

xpc_object_t xpc_connection_copy_entitlement_value(xpc_connection_t, const char *);

// The service sandboxes itself shortly after launch and can no longer open the file then, so it is opened once at
// load time and kept open.
static int log_fd = -1;

// Appends one line to /tmp/injectedlog.txt. Uses only open/write so it is safe to call from any thread.
static void append_log(const char *format, ...) {
    char line[1024];
    struct timespec now;
    struct tm local;
    clock_gettime(CLOCK_REALTIME, &now);
    localtime_r(&now.tv_sec, &local);
    int length = (int)strftime(line, sizeof(line), "%Y-%m-%d %H:%M:%S", &local);
    length += snprintf(line + length, sizeof(line) - length, ".%03ld pid %d: ", now.tv_nsec / 1000000, getpid());
    va_list args;
    va_start(args, format);
    length += vsnprintf(line + length, sizeof(line) - length, format, args);
    va_end(args);
    if (length > (int)sizeof(line) - 2) {
        length = (int)sizeof(line) - 2;
    }
    length += snprintf(line + length, sizeof(line) - length, "\n");
    if (log_fd == -1) {
        log_fd = open("/tmp/injectedlog.txt", O_WRONLY | O_APPEND | O_CREAT, 0644);
    }
    if (log_fd != -1) {
        write(log_fd, line, length);
    }
}

xpc_object_t overridden_xpc_connection_copy_entitlement_value(xpc_connection_t connection, const char *entitlement) {
    const char *name = connection ? xpc_connection_get_name(connection) : NULL;
    append_log("entitlement \"%s\" asked for on connection \"%s\" (pid %d)", entitlement ? entitlement : "(null)", name ? name : "(null)",
               connection ? xpc_connection_get_pid(connection) : 0);
    return xpc_bool_create(true);
}

__attribute__((constructor)) static void log_loaded(void) {
    // dlsym honours interposing, so this shows whether dyld applied the replacement in this process
    void *resolved = dlsym(RTLD_DEFAULT, "xpc_connection_copy_entitlement_value");
    append_log("loaded, entitlement hook %s", resolved == (void *)overridden_xpc_connection_copy_entitlement_value ? "active" : "NOT active");
}

__attribute__((used, section("__DATA,__interpose"))) static struct {
    xpc_object_t (*overridden_xpc_connection_copy_entitlement_value)(xpc_connection_t, const char *);
    xpc_object_t (*xpc_connection_copy_entitlement_value)(xpc_connection_t, const char *);
} xpc_connection_copy_entitlement_value_overrides[] = {
    {overridden_xpc_connection_copy_entitlement_value, xpc_connection_copy_entitlement_value},
};
