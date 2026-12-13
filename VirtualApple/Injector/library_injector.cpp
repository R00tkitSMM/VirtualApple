// To compile: clang++ -arch x86_64 -arch arm64 -arch arm64e -std=c++20 library_injector.cpp -lbsm -lEndpointSecurity -o library_injector,
// then codesign with com.apple.developer.endpoint-security.client and run the
// program as root.

#include <EndpointSecurity/EndpointSecurity.h>
#include <algorithm>
#include <array>
#include <bsm/libbsm.h>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <dispatch/dispatch.h>
#include <functional>
#include <iomanip>
#include <iostream>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#ifdef __arm64__
#include <mach/arm/thread_state.h>
#elif __x86_64__
#include <mach/i386/thread_state.h>
#else
#error "Only arm64 and x86_64 are currently supported"
#endif
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif
#include <regex>
#include <sstream>
#include <span>
#include <stdexcept>
#include <string>
#include <sys/ptrace.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <vector>

#define ensure(condition)                                                                                         \
	do {                                                                                                          \
		if (!(condition)) {                                                                                       \
			throw std::runtime_error(std::string("") + "Check \"" + #condition "\" failed at " +                  \
			                         __FILE__ + ":" + std::to_string(__LINE__) + " in function " + __FUNCTION__); \
		}                                                                                                         \
	} while (0)

// Like ensure(), but reports the Mach call and its error
#define ensure_mach(call)                                                                                       \
	do {                                                                                                        \
		auto error = (call);                                                                                    \
		if (error != KERN_SUCCESS) {                                                                            \
			throw std::runtime_error(std::string(#call) + " failed with " + mach_error_string(error));           \
		}                                                                                                       \
	} while (0)

// Assembled first so that lines from the Endpoint Security handler and the main queue never interleave
template <typename... Args>
auto log(const Args &...args) {
	auto now = timespec{};
	clock_gettime(CLOCK_REALTIME, &now);
	auto local = tm{};
	localtime_r(&now.tv_sec, &local);
	auto line = std::ostringstream{};
	line << '[' << std::put_time(&local, "%H:%M:%S") << '.' << std::setw(3) << std::setfill('0') << now.tv_nsec / 1'000'000 << "] ";
	(line << ... << args);
	std::cerr << line.str() << std::endl;
}

auto as_hex(std::uintptr_t value) {
	auto string = std::ostringstream{};
	string << "0x" << std::hex << value;
	return string.str();
}

template <typename Iterator>
auto as_hex(Iterator begin, Iterator end) {
	auto string = std::ostringstream{};
	for (; begin != end; ++begin) {
		string << std::hex << std::setw(2) << std::setfill('0') << static_cast<unsigned>(static_cast<unsigned char>(*begin));
	}
	return string.str();
}

// The exception's message plus errno, which says why the call failed if it was a libc one (errno is cleared before
// each attempt so that no stale value is reported)
auto describe(const std::exception &error) {
	auto message = std::string{error.what()};
	auto number = errno;
	if (number) {
		message += " (errno " + std::to_string(number) + ": " + strerror(number) + ")";
	}
	return message;
}

auto describe(es_new_client_result_t result) {
	switch (result) {
	case ES_NEW_CLIENT_RESULT_SUCCESS: return "ES_NEW_CLIENT_RESULT_SUCCESS";
	case ES_NEW_CLIENT_RESULT_ERR_INVALID_ARGUMENT: return "ES_NEW_CLIENT_RESULT_ERR_INVALID_ARGUMENT (one or more invalid arguments were provided)";
	case ES_NEW_CLIENT_RESULT_ERR_INTERNAL: return "ES_NEW_CLIENT_RESULT_ERR_INTERNAL (communication with the ES subsystem failed, or other error condition)";
	case ES_NEW_CLIENT_RESULT_ERR_NOT_ENTITLED: return "ES_NEW_CLIENT_RESULT_ERR_NOT_ENTITLED (the caller is not properly entitled to connect)";
	case ES_NEW_CLIENT_RESULT_ERR_NOT_PERMITTED: return "ES_NEW_CLIENT_RESULT_ERR_NOT_PERMITTED (the caller lacks Transparency, Consent, and Control (TCC) approval from the user)";
	case ES_NEW_CLIENT_RESULT_ERR_NOT_PRIVILEGED: return "ES_NEW_CLIENT_RESULT_ERR_NOT_PRIVILEGED (the caller is not running as root)";
	case ES_NEW_CLIENT_RESULT_ERR_TOO_MANY_CLIENTS: return "ES_NEW_CLIENT_RESULT_ERR_TOO_MANY_CLIENTS";
	}
	return "unknown es_new_client_result_t";
}

#define CS_OPS_STATUS 0
#define CS_ENFORCEMENT 0x00001000

extern "C" {
int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
};

auto is_translated(pid_t pid) {
	auto name = std::array{CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
	kinfo_proc proc;
	size_t size = sizeof(proc);
	ensure(!sysctl(name.data(), name.size(), &proc, &size, nullptr, 0) && size == sizeof(proc));
	return !!(proc.kp_proc.p_flag & P_TRANSLATED);
}

auto is_cs_enforced(pid_t pid) {
	int flags;
	ensure(!csops(pid, CS_OPS_STATUS, &flags, sizeof(flags)));
	return !!(flags & CS_ENFORCEMENT);
}

template <typename T>
T scan(task_port_t task, std::uintptr_t &address) {
	T t;
	vm_size_t count;
	ensure_mach(vm_read_overwrite(task, address, sizeof(t), reinterpret_cast<pointer_t>(&t), &count));
	ensure(count == sizeof(t));
	address += sizeof(t);
	return t;
}

std::vector<std::uintptr_t> read_string_array(task_port_t task, std::uintptr_t &base) {
	auto strings = std::vector<std::uintptr_t>{};
	std::uintptr_t string;
	do {
		string = scan<std::uintptr_t>(task, base);
		strings.push_back(string);
	} while (string);
	strings.pop_back();
	return strings;
}

std::string read_string(task_port_t task, std::uintptr_t address) {
	auto string = std::string{};
	char c;
	do {
		c = scan<char>(task, address);
		string.push_back(c);
	} while (c);
	string.pop_back();
	return string;
}

// dyld skips a library it cannot load (missing, wrong architecture, ...) without telling anyone, so look for it among
// the process's images once it has started
auto report_loaded(pid_t pid, task_t task, const std::string &library) {
	try {
		errno = 0;
		task_dyld_info_data_t info;
		mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
		ensure_mach(task_info(task, TASK_DYLD_INFO, reinterpret_cast<task_info_t>(&info), &count));
		ensure(info.all_image_info_addr);
		// dyld_all_image_infos starts with version, infoArrayCount and infoArray
		auto address = static_cast<std::uintptr_t>(info.all_image_info_addr) + sizeof(uint32_t);
		auto number = scan<uint32_t>(task, address);
		auto array = scan<std::uintptr_t>(task, address);
		auto leaf = library.substr(library.find_last_of('/') + 1);
		for (uint32_t i = 0; i < number; ++i) {
			// dyld_image_info is imageLoadAddress, imageFilePath and imageFileModDate
			auto pointer = array + i * 3 * sizeof(std::uintptr_t) + sizeof(std::uintptr_t);
			auto path = read_string(task, scan<std::uintptr_t>(task, pointer));
			if (path == library || path.ends_with("/" + leaf)) {
				log("pid ", pid, ": ", library, " is loaded");
				return;
			}
		}
		log("pid ", pid, ": ", library, " is not loaded, dyld skipped it (check that the file exists and its architecture matches the process)");
	} catch (const std::exception &error) {
		log("pid ", pid, ": couldn't tell whether ", library, " is loaded: ", describe(error));
	}
}

std::uintptr_t rearrange_stack(pid_t pid, task_port_t task, const std::string &library, std::uintptr_t sp) {
	auto original = sp;
	auto loadAddress = scan<std::uintptr_t>(task, sp);
	auto argc = scan<std::uintptr_t>(task, sp);

	auto argvAddresses = read_string_array(task, sp);
	auto envpAddresses = read_string_array(task, sp);
	auto appleAddresses = read_string_array(task, sp);

	auto stringReader = std::bind(read_string, task, std::placeholders::_1);
	auto argv = std::vector<std::string>{};
	std::transform(argvAddresses.begin(), argvAddresses.end(), std::back_inserter(argv), stringReader);
	auto envp = std::vector<std::string>{};
	std::transform(envpAddresses.begin(), envpAddresses.end(), std::back_inserter(envp), stringReader);
	auto apple = std::vector<std::string>{};
	std::transform(appleAddresses.begin(), appleAddresses.end(), std::back_inserter(apple), stringReader);

	auto dyld_insert_libraries = std::find_if(envp.begin(), envp.end(), [](const auto &string) {
		return string.starts_with("DYLD_INSERT_LIBRARIES=");
	});
	if (dyld_insert_libraries != envp.end()) {
		*dyld_insert_libraries += ":" + library;
	} else {
		auto variable = "DYLD_INSERT_LIBRARIES=" + library;
		envp.push_back(variable);
	}
	envp.push_back("DYLD_SHARED_REGION=1");

	argvAddresses.clear();
	envpAddresses.clear();
	appleAddresses.clear();

	auto strings = std::vector<char>{};
	auto arrayGenerator = [&strings](auto &addresses, const auto &string) {
		addresses.push_back(strings.size());
		std::copy(string.begin(), string.end(), std::back_inserter(strings));
		strings.push_back('\0');
	};
	std::for_each(argv.begin(), argv.end(), std::bind(arrayGenerator, std::ref(argvAddresses), std::placeholders::_1));
	std::for_each(envp.begin(), envp.end(), std::bind(arrayGenerator, std::ref(envpAddresses), std::placeholders::_1));
	std::for_each(apple.begin(), apple.end(), std::bind(arrayGenerator, std::ref(appleAddresses), std::placeholders::_1));

	sp -= strings.size();
	sp = sp / sizeof(std::uintptr_t) * sizeof(std::uintptr_t);
	ensure_mach(vm_write(task, sp, reinterpret_cast<vm_offset_t>(strings.data()), strings.size()));

	auto rebaser = [sp](auto &&address) {
		address += sp;
	};
	std::for_each(argvAddresses.begin(), argvAddresses.end(), rebaser);
	std::for_each(envpAddresses.begin(), envpAddresses.end(), rebaser);
	std::for_each(appleAddresses.begin(), appleAddresses.end(), rebaser);

	auto addresses = std::vector<std::uintptr_t>{};
	std::copy(argvAddresses.begin(), argvAddresses.end(), std::back_inserter(addresses));
	addresses.push_back(0);
	std::copy(envpAddresses.begin(), envpAddresses.end(), std::back_inserter(addresses));
	addresses.push_back(0);
	std::copy(appleAddresses.begin(), appleAddresses.end(), std::back_inserter(addresses));
	addresses.push_back(0);

	sp -= addresses.size() * sizeof(std::uintptr_t);
	ensure_mach(vm_write(task, sp, reinterpret_cast<vm_offset_t>(addresses.data()), addresses.size() * sizeof(std::uintptr_t)));
	sp -= sizeof(std::uintptr_t);
	ensure_mach(vm_write(task, sp, reinterpret_cast<vm_offset_t>(&argc), sizeof(std::uintptr_t)));
	sp -= sizeof(std::uintptr_t);
	ensure_mach(vm_write(task, sp, reinterpret_cast<vm_offset_t>(&loadAddress), sizeof(std::uintptr_t)));
	log("pid ", pid, ": put DYLD_INSERT_LIBRARIES=", library, " and DYLD_SHARED_REGION=1 on the stack, sp ", as_hex(original), " -> ", as_hex(sp),
	    " (", original - sp, " bytes)");
	return sp;
}

__asm__(
    ".globl _amfi_flags_patch_start\n"
    ".globl _amfi_flags_patch_end\n"
    "_amfi_flags_patch_start:\n"
#if __arm64__
    "\tmov x2, #0xff\n"
    "\tstr x2, [x1]\n"
    "\tmov x0, #0\n"
    "\tret\n"
#elif __x86_64__
    ".intel_syntax noprefix\n"
    "\tmov QWORD PTR [rsi], 0xff\n"
    "\txor rax, rax\n"
    "\tret\n"
#endif
    "_amfi_flags_patch_end:\n");

extern char amfi_flags_patch_start;
extern char amfi_flags_patch_end;

#if __arm64__
// This is a clever but incredibly lazy patch. On arm64, the first five
// instructions of _dyld_start are as follows:
//
// 		mov    x0, sp
// 		and    sp, x0, #~15
// 		mov    fp, #0
// 		mov    lr, #0
// 		b      start
//
// We need to bump sp down a bit due to injecting DYLD_INSERT_LIBRARIES, but
// because of thread_set_state_allowed we can't set it directly. So we inject
// instructions to do it in here. At process startup fp and lr happen to be set
// to 0 by the kernel already, which gives us the space to sneak in two extra
// instructions. (If we wanted to be slightly less lazy, we could take advantage
// of the kernel's laziness and align sp ourselves when writing the initial
// stack. This would let us overwrite the instruction aligning sp.)
__asm__(
    ".globl _dyld_start_patch_start\n"
    ".globl _dyld_start_patch_end\n"
    ".globl _dyld_start_check_start\n"
    ".globl _dyld_start_check_end\n"
    "\n"
    "_dyld_start_patch_start:\n"
    "_dyld_start_check_start:\n"
    /* sub sp, sp, [offset & 0xfff] */          // Added dynamically
    /* sub sp, sp, [offset & ~0xfff], lsl 12 */ // Added dynamically
    "mov x0, sp\n"
    "and sp, x0, #~15\n"
    "_dyld_start_patch_end:\n"
    // Used as a sanity check
    "mov fp, #0\n"
    "mov lr, #0\n"
    "_dyld_start_check_end:\n");
#elif __x86_64__
// A similar patch for x86_64. The initial sequence is this:
//
// 		mov    rdi, rsp
// 		and    rsp, -16
// 		mov    rbp, 0
// 		push   0
// 		jmp    start
//
// We can golf it down with code that is equivalent (save for xor ebp, ebp,
// which sets flags-but in this case it doesn't adjust them from what the
// kernel sets already, and there isn't any code that relies on its value
// anyway).
__asm__(
    ".intel_syntax noprefix\n"
    ".globl _dyld_start_patch_start\n"
    ".globl _dyld_start_patch_end\n"
    ".globl _dyld_start_check_start\n"
    ".globl _dyld_start_check_end\n"
    "\n"
    "_dyld_start_patch_start:\n"
    /* sub rsp, [offset] */ // Added dynamically
    "push rsp\n"
    "pop rdi\n"
    "and rsp, -16\n"
    "xor ebp, ebp\n"
    "push rbp\n"
    "_dyld_start_patch_end:\n"
    "_dyld_start_check_start:\n"
    "mov rdi, rsp\n"
    "and rsp, -16\n"
    "mov rbp, 0\n"
    "push 0\n"
    "_dyld_start_check_end:\n");
#endif
extern char dyld_start_patch_start;
extern char dyld_start_patch_end;
extern char dyld_start_check_start;
extern char dyld_start_check_end;

void write_patch(task_t task, std::uintptr_t address, void *patch_start, void *patch_end) {
	ensure_mach(vm_protect(task, address / PAGE_SIZE * PAGE_SIZE, PAGE_SIZE, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY));
	ensure_mach(vm_write(task, address, reinterpret_cast<vm_offset_t>(patch_start), reinterpret_cast<std::uintptr_t>(patch_end) - reinterpret_cast<std::uintptr_t>(patch_start)));
	ensure_mach(vm_protect(task, address / PAGE_SIZE * PAGE_SIZE, PAGE_SIZE, false, VM_PROT_READ | VM_PROT_EXECUTE));
}

void patch_restrictions(pid_t pid, task_t task, std::uintptr_t pc) {
	task_dyld_info_data_t dyldInfo;
	mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
	ensure_mach(task_info(mach_task_self(), TASK_DYLD_INFO, reinterpret_cast<task_info_t>(&dyldInfo), &count));
	auto all_image_infos = reinterpret_cast<dyld_all_image_infos *>(dyldInfo.all_image_info_addr);
	ensure(all_image_infos->dyldImageLoadAddress);
	const auto header = reinterpret_cast<const mach_header_64 *>(all_image_infos->dyldImageLoadAddress);
	auto location = reinterpret_cast<std::uintptr_t>(header + 1);
	auto base = reinterpret_cast<std::uintptr_t>(header);
	for (unsigned i = 0; i < header->ncmds; ++i) {
		auto command = reinterpret_cast<load_command *>(location);
		if (command->cmd == LC_SYMTAB) {
			auto command = reinterpret_cast<symtab_command *>(location);
			auto symbols = std::span{reinterpret_cast<nlist_64 *>(base + command->symoff), command->nsyms};
			auto _dyld_start = std::find_if(symbols.begin(), symbols.end(), [base, command](const auto &symbol) {
				return !std::strcmp(reinterpret_cast<char *>(base + command->stroff) + symbol.n_un.n_strx, "__dyld_start");
			});
			ensure(_dyld_start != symbols.end());
			auto amfi_check_dyld_policy_self = std::find_if(symbols.begin(), symbols.end(), [base, command](const auto &symbol) {
				return !std::strcmp(reinterpret_cast<char *>(base + command->stroff) + symbol.n_un.n_strx, "_amfi_check_dyld_policy_self");
			});
			ensure(amfi_check_dyld_policy_self != symbols.end());
			auto address = pc + amfi_check_dyld_policy_self->n_value - _dyld_start->n_value;
			write_patch(task, address, &amfi_flags_patch_start, &amfi_flags_patch_end);
			log("pid ", pid, ": patched _amfi_check_dyld_policy_self at ", as_hex(address));
			return;
		}
		location += command->cmdsize;
	}
	ensure(false);
}

void inject(pid_t pid, const std::string &library) {
	task_port_t task;
	ensure_mach(task_for_pid(mach_task_self(), pid, &task));
	log("pid ", pid, ": got the task port");
	thread_act_array_t threads;
	mach_msg_type_number_t count;
	ensure_mach(task_threads(task, &threads, &count));
	ensure(count == 1);
#if __arm64__
	arm_thread_state64_t state;
	count = ARM_THREAD_STATE64_COUNT;
	thread_state_flavor_t flavor = ARM_THREAD_STATE64;
#elif __x86_64__
	x86_thread_state64_t state;
	count = x86_THREAD_STATE64_COUNT;
	thread_state_flavor_t flavor = x86_THREAD_STATE64;
#endif
	ensure_mach(thread_get_state(*threads, flavor, reinterpret_cast<thread_state_t>(&state), &count));

#if __arm64__
	ensure_mach(thread_convert_thread_state(*threads, THREAD_CONVERT_THREAD_STATE_TO_SELF, flavor, reinterpret_cast<thread_state_t>(&state), count, reinterpret_cast<thread_state_t>(&state), &count));
	auto sp = rearrange_stack(pid, task, library, arm_thread_state64_get_sp(state));
	patch_restrictions(pid, task, arm_thread_state64_get_pc(state));
	if (__builtin_available(macOS 14.4, *)) {
	} else {
		arm_thread_state64_set_sp(state, sp);
		ensure_mach(thread_convert_thread_state(*threads, THREAD_CONVERT_THREAD_STATE_FROM_SELF, flavor, reinterpret_cast<thread_state_t>(&state), count, reinterpret_cast<thread_state_t>(&state), &count));
	}
#elif __x86_64__
	auto sp = rearrange_stack(pid, task, library, static_cast<std::uintptr_t>(state.__rsp));
	state.__rsp = sp;
	patch_restrictions(pid, task, state.__rip);
#endif
	if (__builtin_available(macOS 14.4, *)) {
#if __arm64__
		auto address = arm_thread_state64_get_pc(state);
#elif __x86_64__
		auto address = state.__rip;
#endif
		auto expected = std::span{&dyld_start_check_start, &dyld_start_check_end};
		auto actual = std::vector(expected.begin(), expected.end());
		vm_size_t count;

		ensure_mach(vm_read_overwrite(task, address, actual.size(), reinterpret_cast<pointer_t>(actual.data()), &count));
		ensure(count == expected.size());
		if (!std::equal(expected.begin(), expected.end(), actual.begin(), actual.end())) {
			throw std::runtime_error("unexpected instructions at dyld's entry point: " + as_hex(actual.begin(), actual.end()) +
			                         " instead of " + as_hex(expected.begin(), expected.end()));
		}

#if __arm64__
		auto difference = arm_thread_state64_get_sp(state) - sp;
		auto stack_adjustment = std::array{
		    // sub sp, sp, difference & 0xfff
		    std::byte{0xff},
		    static_cast<std::byte>(0x03 | (difference & 0x3f) << 2),
		    static_cast<std::byte>(0x00 | (difference & 0xfc0) >> 6),
		    std::byte{0xd1},
		    // sub sp, sp, difference & ~0xfff, lsl #12
		    std::byte{0xff},
		    static_cast<std::byte>(0x03 | ((difference >> 12) & 0x3f) << 2),
		    static_cast<std::byte>(0x40 | ((difference >> 12) & 0xfc0) >> 6),
		    std::byte{0xd1},
		};
#elif __x86_64__
		auto difference = state.__rsp - sp;
		auto stack_adjustment = std::array{
		    // sub rsp, difference
		    std::byte{0x48},
		    std::byte{0x81},
		    std::byte{0xec},
		    static_cast<std::byte>((difference >> 0) & 0xff),
		    static_cast<std::byte>((difference >> 8) & 0xff),
		    static_cast<std::byte>((difference >> 16) & 0xff),
		    static_cast<std::byte>((difference >> 24) & 0xff),
		};
#endif
		write_patch(task, address, stack_adjustment.begin(), stack_adjustment.end());
		write_patch(task, address + stack_adjustment.size(), &dyld_start_patch_start, &dyld_start_patch_end);
		log("pid ", pid, ": patched dyld's entry point at ", as_hex(address));

	} else {
		ensure_mach(thread_set_state(*threads, flavor, reinterpret_cast<thread_state_t>(&state), count));
	}

	mach_port_deallocate(mach_task_self(), *threads);
	vm_deallocate(mach_task_self(), (vm_address_t)threads, sizeof(*threads));
	log("pid ", pid, ": injection finished");
	auto path = std::string{library};
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2'000'000'000), dispatch_get_main_queue(), ^{
		report_loaded(pid, task, path);
	});
}

void handle_message(es_client_t *client, const es_message_t *message, const std::vector<std::regex> &processes, const std::string &library, bool verbose) {
	switch (message->event_type) {
	case ES_EVENT_TYPE_AUTH_EXEC: {
		const char *name = message->event.exec.target->executable->path.data;
		pid_t pid = audit_token_to_pid(message->process->audit_token);
		auto process = std::find_if(processes.begin(), processes.end(), [name](const auto &process) {
			return std::regex_search(name, process);
		});
		if (process == processes.end()) {
			if (verbose) {
				log("pid ", pid, ": ignoring exec of ", name);
			}
			es_respond_auth_result(client, message, ES_AUTH_RESULT_ALLOW, false);
			break;
		}
		log("pid ", pid, ": exec of ", name, " matches, injecting ", library);
		// A failed injection is only reported: the injector keeps running and the process starts without the library.
		errno = 0;
		try {
			if (is_translated(getpid()) != is_translated(pid)) {
				log("pid ", pid, ": skipping because only one of this process and the target runs under Rosetta");
			} else {
				if (is_cs_enforced(pid)) {
					ensure(!ptrace(PT_ATTACHEXC, pid, nullptr, 0));
					log("pid ", pid, ": code signing is enforced, attached with ptrace");
					// Work around FB9786809
					dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1'000'000'000), dispatch_get_main_queue(), ^{
						errno = 0;
						try {
							ensure(!ptrace(PT_DETACH, pid, nullptr, 0));
							log("pid ", pid, ": detached from ptrace");
						} catch (const std::exception &error) {
							log("pid ", pid, ": failed to detach from ptrace: ", describe(error));
						}
					});
				}
				inject(pid, library);
			}
		} catch (const std::exception &error) {
			log("pid ", pid, ": injection failed: ", describe(error));
		}
		es_respond_auth_result(client, message, ES_AUTH_RESULT_ALLOW, false);
		break;
	}
	default:
		ensure(false && "Unexpected event type!");
	}
}

int main(int argc, char **argv, char **envp) {
	if (!getenv("DYLD_SHARED_REGION")) {
		uint32_t length = 0;
		std::string path;
		_NSGetExecutablePath(path.data(), &length);
		path = std::string(length, '\0');
		ensure(!_NSGetExecutablePath(path.data(), &length));
		std::vector<const char *> environment;
		while (*envp) {
			environment.push_back(*envp++);
		}
		// This happens to disable dyld-in-cache.
		environment.push_back("DYLD_SHARED_REGION=1");
		environment.push_back(nullptr);
		log("re-executing with DYLD_SHARED_REGION=1");
		execve(path.c_str(), argv, const_cast<char **>(environment.data()));
		ensure(false);
	}

	auto verbose = false;
	std::vector<char *> arguments;
	for (auto argument : std::span(argv + 1, argc - 1)) {
		if (!std::strcmp(argument, "-v")) {
			verbose = true;
		} else {
			arguments.push_back(argument);
		}
	}
	if (arguments.size() < 2) {
		std::cerr << "Usage: " << *argv << " [-v] <library to inject> <process paths...>" << std::endl;
		std::exit(EXIT_FAILURE);
	}

	auto library = std::string{arguments[0]};
	if (!library.starts_with('/')) {
		log("warning: ", library, " is a relative path, the target process may not find it");
	}
	if (access(library.c_str(), R_OK)) {
		log("warning: ", library, " does not exist or can't be read (", strerror(errno), ")");
	}
	std::vector<std::regex> processes;
	for (auto process : std::span(arguments).subspan(1)) {
		log("waiting for exec of ", process);
		processes.push_back(std::regex(process));
	}

	es_client_t *client = NULL;
	auto result = es_new_client(&client, ^(es_client_t *client, const es_message_t *message) {
		handle_message(client, message, processes, library, verbose);
	});
	if (result != ES_NEW_CLIENT_RESULT_SUCCESS) {
		log("error: es_new_client failed with ", describe(result));
		std::exit(EXIT_FAILURE);
	}
	log("created Endpoint Security client");
	es_event_type_t events[] = {ES_EVENT_TYPE_AUTH_EXEC};
	if (es_subscribe(client, events, sizeof(events) / sizeof(*events)) != ES_RETURN_SUCCESS) {
		log("error: es_subscribe failed");
		std::exit(EXIT_FAILURE);
	}
	log("subscribed to exec authorizations", verbose ? ", logging every exec" : ", use -v to log every exec");
	dispatch_main();
}