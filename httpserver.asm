format ELF64 executable

;; include necessary files
include "./permissions/permission.asm"
include "./check_space_method.asm"
include "./get_method.asm"
include "./check_space_url.asm"
include "./get_url.asm"

SYS_WRITE = 1
SYS_READ = 0
SYS_SOCKET = 41
SYS_CONNECT = 42
SYS_BIND = 49
SYS_LISTEN  = 50
SYS_SETSOCKOPT = 54
SYS_ACCEPT = 43
SYS_OPEN = 2 ;; open file
SYS_STAT = 262 ;; check type of file
SYS_CLOSE = 3
SYS_DUP2 = 33
SYS_FORK = 57
SYS_EXECVE = 59
SYS_WAIT4 = 61
SYS_PIPE = 22
SYS_POLL = 7
SYS_KILL = 62
SYS_FSTAT = 5

;; maximum number of simultaneous connection children
max_connections = 64

;; maximum request-headers size we buffer (including request line)
requestBufSize = 8192


FCGI_BEGIN_REQUEST = 1
FCGI_STDIN = 5

af_inet = 2
af_unix = 1
domain = af_inet ;; af_inet = 2
type = 1 
protocol = 0 ;; default value is 0
phpfpmDomain = af_unix ;; af_unix = 1 

fd dq 0
bufferHtml rb 8192
socketResponse rb requestBufSize
rawRequestBuf rb requestBufSize
bytesReadHtml dq 0
fcgi_response_buffer rb 1024
fcgiRespBuffer rb 1024
optReuseAddr dd 1  ; int 1 for SO_REUSEADDR

rootPathBuff rb 1024
requestUriBuff rb requestBufSize
decodedPathBuf rb 1024
normalizedPathBuf rb 1024
normalizedPathLen dq 0
docrootFd dq -1
statBuff rb 144
slashUrlBuff rb 1024
reqRouteBuff rb 1024
tmp_reqRouteBuff rb 1024

paramBuff dq 0
bytesReadPhp dq 0
requestUriPtr dq 0
requestUriLen dq 0

fcgi_param1_buf rb 1024

testbuff rb 256

;;creating socket
macro socket Domain, Type, Protocol
	mov rax, SYS_SOCKET
	mov rdi, Domain
	mov rsi, Type
	mov rdx, Protocol
	syscall
end macro

;; create bind
macro bind R12, Address
	mov rax, SYS_BIND
	mov rdi, R12 ;;socket fd
	mov rsi, Address 
	mov rdx, 16
	syscall
end macro

;; create listen
macro listen R12
	mov rax, SYS_LISTEN
	mov rdi, R12 ;;assign socket
	mov rsi, 10 ;;backlog 
	syscall
end macro

;; create accept (captures client address for REMOTE_ADDR and logging)
macro accept R12
	mov qword [clientAddrLen], 16
	mov rax, SYS_ACCEPT
	mov rdi, R12
	lea rsi, [clientAddr]
	lea rdx, [clientAddrLen]
	syscall
end macro

;; reuse address after close
macro sockopt R12, Optval
	mov rax, SYS_SETSOCKOPT    ; SYS_SETSOCKOPT
	mov rdi, R12               ; socket fd
	mov rsi, 1                 ; SOL_SOCKET
	mov rdx, 2                 ; SO_REUSEADDR _ 2 means use address again
	mov r10, Optval            ; pointer to int 1
	mov r8, 4                  ; length of int
	syscall
end macro

;; open dir/file
macro open opDir
	mov rax, SYS_OPEN
	mov rdi, opDir 
	mov rsi, 0
	syscall
end macro

macro write Rdi, Rsi, Rdx
	mov rax, SYS_WRITE
	mov rdi, Rdi 
    mov rsi, Rsi 
     mov rdx, Rdx 
    syscall
end macro

macro connect Rdi, Rsi, Rdx
	mov rax, SYS_CONNECT
	mov rdi, Rdi ;; r15
	mov rsi, Rsi ;; sockaddr
	mov rdx, Rdx ;; size sockaddr
	syscall
end macro

;; write one FastCGI chunk; a short/failed write means the FPM connection broke
macro fcgiWrite fd, buffer, length
	mov rdi, fd
	mov rsi, buffer
	mov rdx, length
	call write_full
	cmp rax, length
	jne err_sockfpm_conn
end macro

macro fcgiHeaders fd, buffer, length
	fcgiWrite fd, buffer, length
end macro

macro fcgiParamHeaders fd, contentLength

	mov byte [paramBuff], 1 ;; version = 1
	mov byte [paramBuff+1], 4 ;; type = 4
	mov byte [paramBuff+2], 0 ;; requestIdB1
	mov byte [paramBuff+3], 1 ;; requestIdB0
	mov rax, contentLength
	mov rdx, rax
	shr rdx, 8
	mov byte [paramBuff+4], dl ;; contentLengthB1 (big endian high byte)
	mov byte [paramBuff+5], al ;; contentLengthB0 (big endian low byte)
	mov byte [paramBuff+6], 0 ;; paddingLength = 0
	mov byte [paramBuff+7], 0 ;; reserved = 0

	fcgiWrite fd, paramBuff, 8 ;; headers is always 8 bytes
end macro

macro fcgiHeadersRequest fd, buffer, length
	fcgiWrite fd, buffer, length
end macro

macro fcgiBeginRequest fd, buffer, length
	fcgiWrite fd, buffer, length
end macro

macro fcgiParamsRequest fd, buffer, length
	fcgiWrite fd, buffer, length
end macro


macro fcgiResponse fd, buffer, length

	mov rax, SYS_READ
	mov rdi, fd 
	mov rsi, buffer
	mov rdx, length
	syscall

end macro

;; init params url length < 128
macro initfcgiparams1_l128 key_name, key_len, value_path, value_len
	mov byte [rdi], key_len 
	mov byte [rdi+1], r9b ;; < 128 _ pass r9b instead of r9 or even value_len beacause r9 is 64bit and could not assign to 8 bytes, so r9b is 8 bytes of r9

	;; copy key to rdi
	mov rsi, key_name
	mov rcx, key_len
	lea rdi, [rdi+2] ;; < 128
	rep movsb

	;; copy value to rdi
	mov rsi, value_path
	mov rcx, value_len
	rep movsb
end macro

;; init params url length > 128
macro initfcgiparams1_g128 key_name, key_len, value_path, encoded_len, value_len
	  
	;; make compatible with > 128 length
	;; set encoded length for value length
    mov byte [rdi], key_len
    mov eax, encoded_len
    mov dword [rdi+1], eax
    lea rdi, [rdi+5]
    
   ;; copy key to rdi
    mov rsi, key_name
    mov ecx, key_len
    rep movsb
    
    ;; copy value to rdi
	;; set value based on actual lenght not encoded length
    mov rsi, value_path
    mov ecx, value_len
    rep movsb
end macro

segment readable executable
entry main
main:
	call ignore_sigpipe ;; a client disconnect must not kill the server
	call install_shutdown_signals ;; graceful stop on SIGINT / SIGTERM
	call install_sigchld ;; wake accept loop to reap finished children
	call load_config ;; read response size limits from server.conf
	call init_docroot ;; build docroot and index paths from config/default
	call open_docroot_fd ;; remember docroot fd for symlink checks
	call www_data_permission ;; make fpm permissions	
	socket domain, type, protocol ;; socket macro

	mov r12, rax ;;copy socket fd to r12
	test rax, rax
	js socket_failed ;; could not create the listening socket

	sockopt r12, optReuseAddr ;; reuse address after close
	
	bind r12, address ;; bind macro
	test rax, rax
	js bind_failed ;; bind failed (port in use, no permission, ...)

	listen r12 ;; listen macro
	test rax, rax
	js listen_failed ;; listen failed

accept_retry:
	cmp byte [shutdownFlag], 1
	je shutdown_exit
	call reap_children
	mov r15, -1 ;; no fpm socket for this request yet
	accept r12 ;; accept macro
	test rax, rax
	js accept_retry ;; retry on transient accept errors

	mov r13, rax ;;result of acceppt, client socket fd	

	;; format client IPv4 for PHP REMOTE_ADDR and the access log
	call format_remote_addr

	;; reject when too many connection children are already active
	cmp qword [activeChildren], max_connections
	jl accept_spawn
	mov qword [logStatus], 503
	mov rdi, r13
	lea rsi, [http_503_header]
	mov rdx, http_503_header_len
	call write_full
	mov rdi, r13
	lea rsi, [err_too_many_conns_msg]
	mov rdx, err_too_many_conns_msg_len
	call write_full
	mov rax, SYS_CLOSE
	mov rdi, r13
	syscall
	call access_log
	jmp accept_retry

accept_spawn:
	;; limit how long the client may take to send its request
	mov rax, SYS_SETSOCKOPT
	mov rdi, r13
	mov rsi, 1 ;; SOL_SOCKET
	mov rdx, 20 ;; SO_RCVTIMEO
	lea r10, [client_timeout_tv]
	mov r8, 16
	syscall

	;; handle each connection in a child so one slow client cannot block others
	mov rax, SYS_FORK
	syscall
	test rax, rax
	js accept_fork_failed
	jz child_handle_request
	inc qword [activeChildren]
	;; parent: close client fd and accept the next connection
	mov rax, SYS_CLOSE
	mov rdi, r13
	syscall
	jmp accept_retry
accept_fork_failed:
	;; fork failed (process limit): report 503 to the client and log it
	mov qword [logStatus], 503
	mov rdi, r13
	lea rsi, [http_503_header]
	mov rdx, http_503_header_len
	call write_full
	mov rdi, r13
	lea rsi, [err_too_many_conns_msg]
	mov rdx, err_too_many_conns_msg_len
	call write_full
	mov rax, SYS_CLOSE
	mov rdi, r13
	syscall
	call access_log
	jmp accept_retry

child_handle_request:
	;; child: close listening socket (the parent keeps it open)
	mov rax, SYS_CLOSE
	mov rdi, r12
	syscall
	mov r12, -1

	;; connection children need the default SIGCHLD so wait4 for exec works
	mov rax, 13 ;; rt_sigaction
	mov rdi, 17 ;; SIGCHLD
	lea rsi, [sigaction_default]
	xor rdx, rdx
	mov r10, 8
	syscall

	;; start a request on this connection (reused for keep-alive)
	mov qword [connPos], 0
	mov qword [connLen], 0
request_start:
	mov byte [responseKeepAlive], 0
	mov byte [responseLogged], 0
	mov byte [indexFallback], 0

	;; carry over unread bytes from the previous request (pipelining)
	mov rcx, [connLen]
	mov rax, [connPos]
	cmp rcx, rax
	jbe rs_no_leftover
	sub rcx, rax
	mov r14, rcx
	lea rsi, [socketResponse]
	add rsi, rax
	lea rdi, [socketResponse]
	rep movsb
	jmp rs_leftover_ready
rs_no_leftover:
	xor r14, r14
rs_leftover_ready:
	mov qword [connPos], 0
	mov qword [connLen], 0

	;; if the buffered bytes already contain \r\n\r\n parse them first
	test r14, r14
	jz request_read_loop
	xor rcx, rcx
request_scan_buffered:
	lea rax, [rcx+4]
	cmp rax, r14
	ja request_not_complete
	cmp byte [socketResponse+rcx], 13
	jne request_scan_next
	cmp byte [socketResponse+rcx+1], 10
	jne request_scan_next
	cmp byte [socketResponse+rcx+2], 13
	jne request_scan_next
	cmp byte [socketResponse+rcx+3], 10
	jne request_scan_next
	lea rax, [rcx+4]
	cmp rax, [maxRequestHeaderSize]
	ja request_headers_too_large
	mov [requestHeaderLen], rax
	jmp request_read_done
request_scan_next:
	inc rcx
	jmp request_scan_buffered

	;; read until the end of headers (\r\n\r\n), EOF, or buffer full
request_read_loop:
	mov rdx, [maxRequestHeaderSize]
	sub rdx, r14
	jbe request_headers_too_large
	mov rax, SYS_READ
	mov rdi, r13
	lea rsi, [socketResponse]
	add rsi, r14
	syscall
	test rax, rax
	jg request_read_got
	cmp rax, -4 ;; EINTR: retry
	je request_read_loop
	cmp r14, 0
	jle close ;; nothing read (client gone) - just close
	mov [requestHeaderLen], r14
	jmp request_read_done
request_read_got:
	add r14, rax
	;; look for the blank line (\r\n\r\n) ending the request headers
	xor rcx, rcx
request_find_end:
	lea rax, [rcx+4]
	cmp rax, r14
	ja request_not_complete
	cmp byte [socketResponse+rcx], 13
	jne request_find_next
	cmp byte [socketResponse+rcx+1], 10
	jne request_find_next
	cmp byte [socketResponse+rcx+2], 13
	jne request_find_next
	cmp byte [socketResponse+rcx+3], 10
	jne request_find_next
	lea rax, [rcx+4]
	mov [requestHeaderLen], rax
	jmp request_read_done
request_find_next:
	inc rcx
	jmp request_find_end
request_not_complete:
	mov rax, [maxRequestHeaderSize]
	cmp r14, rax
	jae request_headers_too_large
	jmp request_read_loop
request_headers_too_large:
	jmp error_400_bad_request
request_read_done:
	;; socketResponse[requestHeaderLen..r14) may contain request body bytes
	mov [connLen], r14
	mov rcx, [requestHeaderLen]
	mov [connPos], rcx

	;; keep an unmodified copy of the header block for parsing/forwarding
	mov rax, rcx
	lea rdi, [rawRequestBuf]
	lea rsi, [socketResponse]
	rep movsb
	mov byte [rawRequestBuf+rax], 0

	;; strict HTTP syntax / header checks before touching routing
	call validate_request_line
	test rax, rax
	jnz error_400_bad_request

	call parse_request_headers
	cmp rax, 2
	je error_413_payload_too_large
	test rax, rax
	jnz error_400_bad_request

	call get_method ;; check the parsed request method

	call read_request_body
	cmp rax, 2
	je error_413_payload_too_large
	test rax, rax
	jnz error_400_bad_request

	mov rsi, [requestTargetPtr]
	mov rdx, [requestTargetLen]
	call get_url ;; parse/decode url into rootPathBuff and set rbx

after_get_url:
	;; check dir/file type
	mov rax, SYS_STAT ;; 262
	mov rdi, -100 ;; current dir
	mov rsi, rootPathBuff 
	mov rdx, statBuff
	mov r10, 0 ;; flags = 0 its necessary
	syscall

	;; check SYS_STAT status
	cmp rax, 0	
	jl error_404 ;; throws error later	

	;; you can see dir and files numbers in /usr/include/x86_64-linux-gnu/bits/stat.h
	;; st_mode is on byte 24
	mov eax, dword [statBuff+24]
	and eax, 0xF000 ;; seperate permissions from type
	mov dword [statBuff], eax
	
	cmp eax, 0x4000 ;; directory type
	je route_request
	jmp open_other_files

route_request:
	mov rcx, rbx
	sub rbx, 1 ;; sub null terminated \0 	

	;; check here for endian slash later
	cmp byte [rootPathBuff+rbx-1], "/"
	jne without_slash_url
	jmp ending_slash_url

without_slash_url:
	
	lea rdi, [reqRouteBuff]
	mov rsi, rootPathBuff
	rep movsb
	lea rdi, [reqRouteBuff+rbx]
	mov rsi, slashChars	
	mov rcx, 1
	rep movsb

	add rbx, 1

	jmp final_req_url

ending_slash_url:

	;; store rootPathBuff in a larger rb
	lea rdi, [reqRouteBuff]
	mov rsi, rootPathBuff
	rep movsb	

	jmp final_req_url

final_req_url:

	;; use for index.html case
	mov rsi, reqRouteBuff
	mov rdi, tmp_reqRouteBuff
	mov rcx, rbx ;; copy the full directory path
	rep movsb

	lea rdi, [tmp_reqRouteBuff+rbx]
	mov rsi, static_html_index_path	
	mov rcx, 10 ;; length of index.html
	rep movsb

	;; append static_php_index_path after reqRouteBuff
	lea rdi, [reqRouteBuff+rbx]
	mov rsi, static_php_index_path	
	mov rcx, 9 ;; length of index.php
	rep movsb

	add rbx, 9 ;; recalculate rbx + 9 

	open reqRouteBuff
	test rax, rax
	jl finalHtml
	mov byte [indexFallback], 1 ;; directory index -> index.html fallback if fpm is down
	jmp route_php

finalHtml:

	add rbx, 10 ;; recalculate rbx + 10 

	open tmp_reqRouteBuff
	test rax, rax
	jl error_404
	;; static directory index only supports GET/HEAD
	cmp byte [isGet], 1
	je final_html_ok
	cmp byte [isHead], 1
	je final_html_ok
	mov rdi, rax
	mov rax, SYS_CLOSE
	syscall
	jmp error_405_method_not_allowed
final_html_ok:
	lea rdx, [tmp_reqRouteBuff]
	mov [staticPathPtr], rdx
	jmp handle_requests

route_php:
	;; fpm opens the index file itself; close the detection fd to avoid leaks
	mov rdi, rax
	mov rax, SYS_CLOSE
	syscall
	mov r8, reqRouteBuff	
	mov r9, rbx
	jmp php_fpm
 
open_other_files:
	open rootPathBuff ;; open other files except index
	test rax,rax
	jl error_404
	mov [exec_file_fd], rax ;; remember opened fd (needed for static fallback)

	mov rcx, rbx ;; full path length (incl. null)
	
	sub rcx, 5 ;; point to start of .php
	
	cmp byte [rootPathBuff+rcx],"."
	je check_other_php
	jmp try_exec

check_other_php:
	cmp byte [rootPathBuff+rcx+1],"p"
	jne try_exec

	cmp byte [rootPathBuff+rcx+2],"h"
	jne try_exec
	
	cmp byte [rootPathBuff+rcx+3],"p"
	jne non_php_method_check

	mov r8, rootPathBuff ;; buffer
	add rcx, 4 ;; restore the actual length of url - null terminated
	mov r9, rcx ;; length

	;; fpm opens the script itself; close the detection fd to avoid leaks
	mov rax, SYS_CLOSE
	mov rdi, [exec_file_fd]
	syscall

	jmp php_fpm

non_php_method_check:
	;; static files and executables only support GET/HEAD
	cmp byte [isGet], 1
	je try_exec
	cmp byte [isHead], 1
	je try_exec
	mov rdi, [exec_file_fd]
	mov rax, SYS_CLOSE
	syscall
	jmp error_405_method_not_allowed

;; decide whether the requested file should be executed (ELF binary or .so)
try_exec:
	;; static files and executables only support GET/HEAD
	cmp byte [isGet], 1
	je try_exec_ok
	cmp byte [isHead], 1
	je try_exec_ok
	mov rdi, [exec_file_fd]
	mov rax, SYS_CLOSE
	syscall
	jmp error_405_method_not_allowed
try_exec_ok:
	;; scan filename backwards for a ".so" suffix (also matches lib.so.N)
	sub rbx, 2           ;; index of last real character (rbx = length incl null)
scan_so:
	cmp rbx, 0
	jle check_exec_bit
	cmp byte [rootPathBuff+rbx], '.'
	jne scan_so_dec
	cmp byte [rootPathBuff+rbx+1], 's'
	jne scan_so_dec
	cmp byte [rootPathBuff+rbx+2], 'o'
	je is_so_file
scan_so_dec:
	dec rbx
	jmp scan_so

is_so_file:
	mov byte [exec_kind], 1 ;; 1 = shared library -> run via ld.so
	jmp exec_prepare

check_exec_bit:
	;; execute only if any execute permission bit is set
	mov eax, dword [statBuff+24]
	test eax, 0x49       ;; 0o111 in low bits
	jz serve_static
	mov byte [exec_kind], 0 ;; 0 = regular executable
	jmp exec_prepare

serve_static:
	lea rdx, [rootPathBuff]
	mov [staticPathPtr], rdx
	mov rax, [exec_file_fd] ;; restore fd for handle_requests
	jmp handle_requests

;; send headers, run the program, forward its output through a pipe (size-limited)
exec_prepare:
	mov r15, -1 ;; make sure close: does not close an inherited fpm fd

	;; close the fd we opened just for detection
	mov rax, SYS_CLOSE
	mov rdi, [exec_file_fd]
	syscall

	;; HTTP headers first so the forwarded body lands after them
	mov qword [logStatus], 200
	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, http_exec_header
	mov rdx, http_exec_header_len
	syscall

	;; HEAD: headers only, do not run the program
	cmp byte [isHead], 1
	je close

	;; create a pipe for the child's stdout/stderr
	mov rax, SYS_PIPE
	lea rdi, [exec_pipefd]
	syscall
	test rax, rax
	jl exec_pipe_create_fail

	mov rax, SYS_FORK
	syscall
	test rax, rax
	jl exec_pipe_fail    ;; fork failed
	jz exec_child

	;; parent: remember pid and close the write end
	mov [exec_child_pid], rax
	mov rax, SYS_CLOSE
	mov edi, [exec_pipefd+4]
	syscall

	;; forward child output up to max_exec_output_size (0 = unlimited)
	xor rbx, rbx
exec_fwd_loop:
	;; wait for child output; a silent hung child is killed after timeout
	mov eax, [exec_pipefd]
	mov [exec_pollfd], eax
	mov word [exec_pollfd+4], 1 ;; POLLIN
	mov word [exec_pollfd+6], 0
	mov rax, SYS_POLL
	lea rdi, [exec_pollfd]
	mov rsi, 1
	mov rdx, [exec_read_timeout_ms]
	syscall
	test rax, rax
	jg exec_fwd_poll_ok
	mov rax, SYS_KILL
	mov rdi, [exec_child_pid]
	mov rsi, 9 ;; SIGKILL
	syscall
	jmp exec_fwd_done
exec_fwd_poll_ok:
	mov rcx, [max_exec_output_size]
	test rcx, rcx
	jz exec_fwd_full
	sub rcx, rbx
	jbe exec_fwd_limit_done         ;; configured limit reached
	mov rdx, rcx
	cmp rdx, 4096
	jbe exec_fwd_ready
exec_fwd_full:
	mov rdx, 4096
exec_fwd_ready:
	mov rax, SYS_READ
	mov edi, [exec_pipefd]
	lea rsi, [exec_fwd_buf]
	syscall
	test rax, rax
	jle exec_fwd_done               ;; EOF or read error
	mov r10, rax
	mov rdi, r13
	lea rsi, [exec_fwd_buf]
	mov rdx, r10
	call write_full
	add rbx, r10
	jmp exec_fwd_loop

exec_fwd_limit_done:
	;; output limit reached: make sure the program stops
	mov rax, SYS_KILL
	mov rdi, [exec_child_pid]
	mov rsi, 9 ;; SIGKILL
	syscall

exec_fwd_done:
	;; close read end; a still-running child gets SIGPIPE at the limit
	mov rax, SYS_CLOSE
	mov edi, [exec_pipefd]
	syscall

	;; reap the child
	mov rdi, [exec_child_pid]
	mov rax, SYS_WAIT4
	xor rsi, rsi
	xor rdx, rdx
	xor r10, r10
	syscall
	jmp close

exec_pipe_create_fail:
	mov rax, SYS_WRITE
	mov rdi, 2
	lea rsi, [err_exec_pipe_msg]
	mov rdx, err_exec_pipe_msg_len
	syscall
	jmp close

exec_pipe_fail:
	;; fork failed: log it, close both pipe ends, and finish the request
	mov rax, SYS_WRITE
	mov rdi, 2
	lea rsi, [err_exec_fork_msg]
	mov rdx, err_exec_fork_msg_len
	syscall
	mov rax, SYS_CLOSE
	mov edi, [exec_pipefd]
	syscall
	mov rax, SYS_CLOSE
	mov edi, [exec_pipefd+4]
	syscall
	jmp close

exec_child:
	;; stdout / stderr -> pipe write end
	mov rax, SYS_DUP2
	mov edi, [exec_pipefd+4]
	mov rsi, 1
	syscall
	mov rax, SYS_DUP2
	mov edi, [exec_pipefd+4]
	mov rsi, 2
	syscall
	;; close pipe fds and inherited sockets in the child
	mov rax, SYS_CLOSE
	mov edi, [exec_pipefd]
	syscall
	mov rax, SYS_CLOSE
	mov edi, [exec_pipefd+4]
	syscall
	mov rax, SYS_CLOSE
	mov rdi, r12
	syscall
	mov rax, SYS_CLOSE
	mov rdi, r13
	syscall
	mov rax, SYS_CLOSE
	mov rdi, r15 ;; inherited fpm socket (-1 when unused)
	syscall

	cmp byte [exec_kind], 1
	je exec_so_child

	;; run compiled executable directly
	mov rax, SYS_EXECVE
	mov rdi, rootPathBuff
	mov rsi, exec_argv
	xor rdx, rdx
	syscall
	jmp exec_child_exit

exec_so_child:
	;; run shared library through the dynamic loader
	mov rax, SYS_EXECVE
	mov rdi, ldso_path
	mov rsi, exec_ldso_argv
	xor rdx, rdx
	syscall

exec_child_exit:
	mov rax, 60
	mov rdi, 1
	syscall


php_fpm:

	;; try each known fpm socket in order until one connects
	lea rbx, [fpmSockets]
php_try_fpm:
	mov r10, [rbx]
	test r10, r10
	jz err_sockfpm_conn ;; no socket reachable
	socket phpfpmDomain, type, protocol
	test rax, rax
	js err_sockfpm_conn
	mov r15, rax ;; sockfd
	connect r15, r10, 110
	test rax, rax
	jge fpm_connected
	mov rax, SYS_CLOSE
	mov rdi, r15
	syscall
	add rbx, 8
	jmp php_try_fpm
fpm_connected:
	;; don't let a stalled FPM connection hang the request forever
	;; (r8/r9 hold script path & length, preserve them across setsockopt)
	push r8
	push r9
	mov rax, SYS_SETSOCKOPT
	mov rdi, r15
	mov rsi, 1 ;; SOL_SOCKET
	mov rdx, 20 ;; SO_RCVTIMEO
	lea r10, [fpm_timeout_tv]
	mov r8, 16
	syscall
	mov rax, SYS_SETSOCKOPT
	mov rdi, r15
	mov rsi, 1 ;; SOL_SOCKET
	mov rdx, 21 ;; SO_SNDTIMEO
	lea r10, [fpm_timeout_tv]
	mov r8, 16
	syscall
	pop r9
	pop r8

	fcgiHeaders r15, fcgi_begin_headers, fcgi_begin_headers_length
	fcgiBeginRequest r15, fcgi_begin, fcgi_begin_length 

	;; check url length
	cmp r9, 128
	jge encode
	jmp l128 ;; < 128

encode:
	mov eax, r9d ;; zero-extend r9 -> eax 32bit
	or eax, 0x80000000 ;; set bit 31 highest bit _ fastcgi knows its 4 byte
	bswap eax ;; make 32bit value to big endian fastcgi accepts it beacause x86 is little endian
	mov r10d, eax
	jmp g128 ;; > 128

;; length < 128 
l128:

	;; init fcgi fcgi_param1 buff for request
	mov rdi, fcgi_param1_buf
	mov r11, rdi
	initfcgiparams1_l128 key_script_filename, 15, r8, r9 ;; r9 is length of url
	jmp fcgi_params_handle

;; length > 128
g128:
	;; init fcgi fcgi_param1 buff for request
	mov rdi, fcgi_param1_buf
	mov r11, rdi
	initfcgiparams1_g128 key_script_filename, 15, r8, r10d, r9d ;; r10d is encoded length of url
	jmp fcgi_params_handle

fcgi_params_handle:

	;; get length of fcgiparams _ store in r9	
	mov rdx, rdi
	sub rdx, r11
	xor r11, r11
	mov r11, rdx
	mov r9, r11
	
	fcgiParamHeaders r15, r9 
	fcgiParamsRequest r15, fcgi_param1_buf, r9
	
	;; reset register for later usage
	xor r11, r11
	xor r9, r9

	;; REQUEST_URI: the saved request URI including query string
	lea rdi, [key_request_uri]
	mov rsi, key_request_uri_len
	mov r8, [requestUriPtr]
	mov r9, [requestUriLen]
	call fcgi_send_param

	;; QUERY_STRING: part of the URI after '?' (or empty)
	lea rdi, [key_query_string]
	mov rsi, key_query_string_len
	call fcgi_send_query_string

	;; REQUEST_METHOD: the parsed method token. For HEAD, execute GET so
	;; PHP produces the body length that GET would return; the body is
	;; still suppressed below, keeping HEAD headers identical to GET.
	lea r8, [methodBuf]
	mov r9, [methodLen]
	cmp byte [isHead], 1
	jne php_request_method_ready
	lea r8, [lit_method_get]
	mov r9, 3
php_request_method_ready:
	lea rdi, [key_fcgi_request_method]
	mov rsi, key_fcgi_request_method_len
	call fcgi_send_param

	;; CONTENT_LENGTH: decoded body length (works for chunked too)
	mov rax, [requestBodyLen]
	lea rdi, [portStrBuf]
	call format_uint
	mov r9, rcx
	lea r8, [portStrBuf]
	lea rdi, [key_fcgi_content_length]
	mov rsi, key_fcgi_content_length_len
	call fcgi_send_param

	;; CONTENT_TYPE: only when the request provided one
	cmp byte [contentTypePresent], 1
	jne php_no_content_type
	mov r8, [contentTypePtr]
	mov r9, [contentTypeLen]
	lea rdi, [key_fcgi_content_type]
	mov rsi, key_fcgi_content_type_len
	call fcgi_send_param
php_no_content_type:

	fcgiParamHeaders r15, fcgi_params_length_4
	fcgiParamsRequest r15, fcgi_params_4, fcgi_params_length_4

	fcgiParamHeaders r15, fcgi_params_length_5
	fcgiParamsRequest r15, fcgi_params_5, fcgi_params_length_5

	fcgiParamHeaders r15, fcgi_params_length_7
	fcgiParamsRequest r15, fcgi_params_7, fcgi_params_length_7

	;; SERVER_PORT: the port this server is actually listening on
	mov rax, [listen_port]
	lea rdi, [portStrBuf]
	call format_uint
	mov r9, rcx
	lea r8, [portStrBuf]
	lea rdi, [key_server_port]
	mov rsi, key_server_port_len
	call fcgi_send_param

	;; REMOTE_ADDR: accept() peer address
	lea rdi, [key_remote_addr]
	mov rsi, key_remote_addr_len
	lea r8, [remoteAddrBuf]
	mov r9, [remoteAddrLen]
	call fcgi_send_param

	;; forward request headers as HTTP_* params (e.g. HTTP_USER_AGENT)
	call fcgi_send_headers
	
	fcgiHeadersRequest r15, fcgi_end_params, fcgi_end_params_length
	call fcgi_send_stdin

	;; read the whole FastCGI response (all records) into phpCgiBuf
	call php_read_cgi

	cmp byte [phpReadErr], 1
	je err_php_timeout
	cmp byte [phpReadErr], 2
	je err_php_gateway
	cmp byte [phpOverflow], 1
	je err_php_too_large

	mov rbx, [phpCgiLen]
	test rbx, rbx
	jz err_php_gateway

	;; locate end of CGI headers (\r\n\r\n)
	lea rsi, [phpCgiBuf]
	xor rcx, rcx
php_find_hdr_end:
	lea rax, [rcx+4]
	cmp rax, rbx
	ja err_php_gateway
	cmp byte [rsi+rcx], 0x0D
	jne php_find_hdr_next
	cmp byte [rsi+rcx+1], 0x0A
	jne php_find_hdr_next
	cmp byte [rsi+rcx+2], 0x0D
	jne php_find_hdr_next
	cmp byte [rsi+rcx+3], 0x0A
	jne php_find_hdr_next
	jmp php_hdr_found
php_find_hdr_next:
	inc rcx
	jmp php_find_hdr_end

php_hdr_found:
	add rcx, 4                    ;; skip \r\n\r\n
	mov rbx, [phpCgiLen]
	sub rbx, rcx                  ;; body length

	;; enforce max_php_response_size (0 = unlimited)
	mov rax, [max_php_response_size]
	test rax, rax
	jz php_size_ok
	cmp rbx, rax
	ja err_php_too_large
php_size_ok:
	;; header block length = body offset - 4
	lea rax, [rcx-4]
	mov [phpHdrLen], rax
	lea r9, [phpCgiBuf]
	add r9, rcx                   ;; body pointer
	mov [phpBodyPtr], r9
	mov [phpBodyLen], rbx

	call send_php_response
	jmp request_finish

;; ---------------------------------------------------------------
;; send_php_response: parse the CGI headers in phpCgiBuf and send
;;   an HTTP/1.1 response using PHP's Status and headers.
;;   Skips Status/Connection/Content-Length/Transfer-Encoding,
;;   adds an accurate Content-Length and Connection: close, then
;;   writes the body. Uses r13 (client fd); preserves r15.
;; ---------------------------------------------------------------
send_php_response:
	push rbx
	push rbp
	push r12
	push r13
	push r14

	mov qword [logStatus], 200
	mov qword [phpStatusPtr], 0
	mov qword [phpStatusLen], 0

	;; PHP responses are always framed with an accurate Content-Length
	mov al, [requestKeepAlive]
	mov [responseKeepAlive], al

	;; ---- pass 1: look for a valid Status: header ----
	lea r12, [phpCgiBuf]
	mov r14, r12
	add r14, [phpHdrLen]
spr_scan1:
	cmp r12, r14
	jae spr_scan1_done

	;; find line end (CR, LF, or header end) -> r8
	mov r8, r12
spr_scan1_eol:
	cmp r8, r14
	jae spr_scan1_eol_found
	mov al, [r8]
	cmp al, 13
	je spr_scan1_eol_found
	cmp al, 10
	je spr_scan1_eol_found
	inc r8
	jmp spr_scan1_eol
spr_scan1_eol_found:
	;; find ':' in [r12, r8) -> r9
	mov r9, r12
spr_scan1_colon:
	cmp r9, r8
	jae spr_scan1_next
	cmp byte [r9], ':'
	je spr_scan1_have_colon
	inc r9
	jmp spr_scan1_colon
spr_scan1_have_colon:
	mov rdi, r12
	mov rsi, r9
	lea rdx, [key_status]
	mov rcx, key_status_len
	call hdr_name_eq
	test rax, rax
	jz spr_scan1_next

	;; value = [r9+1, r8), trim leading spaces/tabs -> r10
	lea r10, [r9+1]
spr_scan1_vskip:
	cmp r10, r8
	jae spr_scan1_next
	mov al, [r10]
	cmp al, ' '
	je spr_scan1_vinc
	cmp al, 9
	je spr_scan1_vinc
	jmp spr_scan1_vtrim
spr_scan1_vinc:
	inc r10
	jmp spr_scan1_vskip
spr_scan1_vtrim:
	;; trim trailing spaces/tabs -> rbp (end pointer)
	mov rbp, r8
spr_scan1_vtrim_loop:
	cmp rbp, r10
	jbe spr_scan1_next
	mov al, [rbp-1]
	cmp al, ' '
	je spr_scan1_vtrim_dec
	cmp al, 9
	je spr_scan1_vtrim_dec
	jmp spr_scan1_vtrim_done
spr_scan1_vtrim_dec:
	dec rbp
	jmp spr_scan1_vtrim_loop
spr_scan1_vtrim_done:
	;; validate a 3-digit HTTP status (100..599)
	mov rsi, r10
	call parse_uint
	cmp rax, 100
	jb spr_scan1_next
	cmp rax, 599
	ja spr_scan1_next
	cmp rsi, rbp
	ja spr_scan1_next
	mov [logStatus], rax
	mov [phpStatusPtr], r10
	sub rbp, r10
	mov [phpStatusLen], rbp
	jmp spr_scan1_done

spr_scan1_next:
	;; advance r12 past this line's terminator
	cmp r8, r14
	jae spr_scan1_done
	mov al, [r8]
	inc r8
	cmp al, 13
	jne spr_scan1_adv_done
	cmp r8, r14
	jae spr_scan1_adv_done
	cmp byte [r8], 10
	jne spr_scan1_adv_done
	inc r8
spr_scan1_adv_done:
	mov r12, r8
	jmp spr_scan1
spr_scan1_done:

	;; ---- pass 2: status line, headers, body ----
	mov rdi, r13
	lea rsi, [http_status_prefix]
	mov rdx, http_status_prefix_len
	call write_full

	mov rsi, [phpStatusPtr]
	mov rdx, [phpStatusLen]
	test rsi, rsi
	jnz spr_status_write
	lea rsi, [http_default_status]
	mov rdx, http_default_status_len
spr_status_write:
	mov rdi, r13
	call write_full

	mov rdi, r13
	lea rsi, [hdr_crlf]
	mov rdx, 2
	call write_full

	mov byte [phpHasContentType], 0
	lea r12, [phpCgiBuf]
	mov r14, r12
	add r14, [phpHdrLen]
spr_scan2:
	cmp r12, r14
	jae spr_scan2_done

	;; find line end -> r8
	mov r8, r12
spr_scan2_eol:
	cmp r8, r14
	jae spr_scan2_eol_found
	mov al, [r8]
	cmp al, 13
	je spr_scan2_eol_found
	cmp al, 10
	je spr_scan2_eol_found
	inc r8
	jmp spr_scan2_eol
spr_scan2_eol_found:
	;; compute next line start -> rbp
	mov rbp, r8
	cmp rbp, r14
	jae spr_scan2_next_ready
	mov al, [rbp]
	inc rbp
	cmp al, 13
	jne spr_scan2_next_ready
	cmp rbp, r14
	jae spr_scan2_next_ready
	cmp byte [rbp], 10
	jne spr_scan2_next_ready
	inc rbp
spr_scan2_next_ready:
	cmp r8, r12
	jbe spr_scan2_next

	;; find ':' -> r9
	mov r9, r12
spr_scan2_colon:
	cmp r9, r8
	jae spr_scan2_next
	cmp byte [r9], ':'
	je spr_scan2_have_colon
	inc r9
	jmp spr_scan2_colon
spr_scan2_have_colon:
	;; skip Status
	mov rdi, r12
	mov rsi, r9
	lea rdx, [key_status]
	mov rcx, key_status_len
	call hdr_name_eq
	test rax, rax
	jnz spr_scan2_next
	;; skip Connection
	mov rdi, r12
	mov rsi, r9
	lea rdx, [key_connection]
	mov rcx, key_connection_len
	call hdr_name_eq
	test rax, rax
	jnz spr_scan2_next
	;; skip Content-Length (we send the accurate one)
	mov rdi, r12
	mov rsi, r9
	lea rdx, [key_content_length]
	mov rcx, key_content_length_len
	call hdr_name_eq
	test rax, rax
	jnz spr_scan2_next
	;; skip Transfer-Encoding
	mov rdi, r12
	mov rsi, r9
	lea rdx, [key_transfer_encoding]
	mov rcx, key_transfer_encoding_len
	call hdr_name_eq
	test rax, rax
	jnz spr_scan2_next
	;; note Content-Type
	mov rdi, r12
	mov rsi, r9
	lea rdx, [key_content_type]
	mov rcx, key_content_type_len
	call hdr_name_eq
	test rax, rax
	jz spr_scan2_emit
	mov byte [phpHasContentType], 1
spr_scan2_emit:
	mov rdi, r13
	mov rsi, r12
	mov rdx, r8
	sub rdx, r12
	call write_full
	mov rdi, r13
	lea rsi, [hdr_crlf]
	mov rdx, 2
	call write_full
spr_scan2_next:
	mov r12, rbp
	jmp spr_scan2
spr_scan2_done:

	;; default Content-Type if PHP did not send one
	cmp byte [phpHasContentType], 1
	je spr_ct_ok
	mov rdi, r13
	lea rsi, [hdr_default_content_type]
	mov rdx, hdr_default_content_type_len
	call write_full
spr_ct_ok:

	;; security headers
	mov rdi, r13
	lea rsi, [hdr_security_headers]
	mov rdx, hdr_security_headers_len
	call write_full

	;; Content-Length: <actual body length>
	mov rdi, r13
	lea rsi, [hdr_content_length]
	mov rdx, hdr_content_length_len
	call write_full
	mov rax, [phpBodyLen]
	lea rdi, [staticHeaderBuf]
	call format_uint
	mov rdi, r13
	lea rsi, [staticHeaderBuf]
	mov rdx, rcx
	call write_full
	mov rdi, r13
	lea rsi, [hdr_crlf]
	mov rdx, 2
	call write_full

	;; Connection header + blank line
	mov rdi, r13
	cmp byte [responseKeepAlive], 1
	je spr_conn_keepalive
	lea rsi, [hdr_connection_close_line]
	mov rdx, hdr_connection_close_line_len
	jmp spr_conn_write
spr_conn_keepalive:
	lea rsi, [hdr_connection_keepalive_line]
	mov rdx, hdr_connection_keepalive_line_len
spr_conn_write:
	call write_full
	mov rdi, r13
	lea rsi, [hdr_crlf]
	mov rdx, 2
	call write_full

	;; body (HEAD sends headers only)
	cmp byte [isHead], 1
	je spr_no_body
	mov rdi, r13
	mov rsi, [phpBodyPtr]
	mov rdx, [phpBodyLen]
	call write_full
spr_no_body:

	pop r14
	pop r13
	pop r12
	pop rbp
	pop rbx
	ret

handle_requests:
	
	mov [fd], rax
	mov qword [logStatus], 200

	;; write HTTP headers first (Content-Type from extension, Content-Length)
	call send_static_headers
	test rax, rax
	jnz static_abort               ;; response (e.g. 503 too large) already sent

	;; HEAD: keep Content-Length but do not send a body
	cmp byte [isHead], 1
	je static_send_done

	mov qword [staticTotal], 0

static_send_loop:
	;; how many bytes are still allowed? (0 = unlimited)
	mov rcx, [max_static_file_size]
	test rcx, rcx
	jz static_chunk_full
	sub rcx, [staticTotal]
	jbe static_send_done          ;; configured limit reached
	mov rdx, rcx
	cmp rdx, 8192
	jbe static_chunk_ready
static_chunk_full:
	mov rdx, 8192
static_chunk_ready:
	mov rax, SYS_READ
	mov rdi, [fd]
	mov rsi, bufferHtml
	syscall
	test rax, rax
	jle static_send_done          ;; EOF or read error
	mov rbx, rax

	mov rdi, r13
	mov rsi, bufferHtml
	mov rdx, rbx
	call write_full

	add [staticTotal], rbx
	jmp static_send_loop

static_send_done:
	;; close file
	mov rax, SYS_CLOSE
	mov rdi, [fd]
	syscall

	;; if the body was shorter than advertised, framing is broken: close
	cmp byte [isHead], 1
	je static_send_keepalive
	mov rax, [staticTotal]
	cmp rax, [staticFileSize]
	je static_send_keepalive
	mov byte [responseKeepAlive], 0
static_send_keepalive:
	jmp request_finish

static_abort:
	;; close the opened file; error response was already sent
	mov rax, SYS_CLOSE
	mov rdi, [fd]
	syscall
	jmp close

request_finish:
	;; successful framed response: reuse the connection when requested
	cmp byte [responseKeepAlive], 1
	jne close
	call access_log
	mov byte [responseLogged], 1
	;; close the FPM socket from this request (if any)
	mov rax, SYS_CLOSE
	mov rdi, r15
	syscall
	mov r15, -1
	jmp request_start

close:
	;; write one access log line to stderr if a response was sent
	cmp byte [responseLogged], 1
	je close_skip_log
	call access_log
close_skip_log:

	;;close fpm socket
    mov rax, 3
    mov rdi, r15
    syscall	

	;;close client socket
	mov rax, 3
	mov rdi, r13
	syscall	
	;; connection child is done: exit (parent keeps serving)
	mov rax, 60
	xor rdi, rdi
	syscall

;; ---------------------------------------------------------------
;; ignore_sigpipe: set SIGPIPE to SIG_IGN so a client that closes
;;   the connection during write does not terminate the server
;; ---------------------------------------------------------------
ignore_sigpipe:
	mov rax, 13 ;; rt_sigaction
	mov rdi, 13 ;; SIGPIPE
	lea rsi, [sigaction_ignore]
	xor rdx, rdx
	mov r10, 8 ;; kernel sigset size
	syscall
	ret

;; ---------------------------------------------------------------
;; install_shutdown_signals: catch SIGINT and SIGTERM so the accept
;;   loop can stop cleanly (no SA_RESTART, so accept returns EINTR)
;; ---------------------------------------------------------------
install_shutdown_signals:
	mov rax, 13 ;; rt_sigaction
	mov rdi, 2 ;; SIGINT
	lea rsi, [sigaction_shutdown]
	xor rdx, rdx
	mov r10, 8
	syscall

	mov rax, 13 ;; rt_sigaction
	mov rdi, 15 ;; SIGTERM
	lea rsi, [sigaction_shutdown]
	xor rdx, rdx
	mov r10, 8
	syscall
	ret

shutdown_signal_handler:
	mov byte [shutdownFlag], 1
	ret

;; ---------------------------------------------------------------
;; install_sigchld: catch SIGCHLD without SA_RESTART so a finished
;;   connection child wakes the blocked accept and is reaped promptly.
;; ---------------------------------------------------------------
install_sigchld:
	mov rax, 13 ;; rt_sigaction
	mov rdi, 17 ;; SIGCHLD
	lea rsi, [sigaction_sigchld]
	xor rdx, rdx
	mov r10, 8
	syscall
	ret

sigchld_signal_handler:
	ret

shutdown_sigreturn:
	mov rax, 15 ;; rt_sigreturn
	syscall

;; ---------------------------------------------------------------
;; reap_children: non-blocking reap of finished connection children
;; ---------------------------------------------------------------
reap_children:
reap_children_loop:
	mov rax, SYS_WAIT4
	mov rdi, -1
	xor rsi, rsi
	mov rdx, 1 ;; WNOHANG
	xor r10, r10
	syscall
	test rax, rax
	jle reap_children_ret
	cmp qword [activeChildren], 0
	jle reap_children_loop
	dec qword [activeChildren]
	jmp reap_children_loop
reap_children_ret:
	ret

;; ---------------------------------------------------------------
;; format_remote_addr: format clientAddr IPv4 as dotted decimal
;;   into remoteAddrBuf, store length in remoteAddrLen.
;; ---------------------------------------------------------------
format_remote_addr:
	push rbx
	lea rdi, [remoteAddrBuf]
	lea rbx, [clientAddr+4]
	mov r8d, 4
format_ra_loop:
	movzx eax, byte [rbx]
	push r8
	call format_uint
	add rdi, rcx
	pop r8
	dec r8d
	jz format_ra_done
	mov byte [rdi], '.'
	inc rdi
	inc rbx
	jmp format_ra_loop
format_ra_done:
	mov byte [rdi], 0
	lea rax, [remoteAddrBuf]
	sub rdi, rax
	mov [remoteAddrLen], rdi
	pop rbx
	ret

;; ---------------------------------------------------------------
;; access_log: write one line to stderr:
;;   <ip> "<request line>" <status>\n
;;   Skipped when no status was set (e.g. client sent nothing).
;; ---------------------------------------------------------------
access_log:
	cmp qword [logStatus], 0
	je access_log_ret

	lea rdi, [accessLogBuf]

	;; remote address
	lea rsi, [remoteAddrBuf]
	mov rcx, [remoteAddrLen]
	test rcx, rcx
	jz access_log_quote1
	rep movsb

access_log_quote1:
	mov rsi, log_quote1
	mov rcx, 2
	rep movsb

	;; request line length: stop at CR, LF or NUL
	lea rsi, [rawRequestBuf]
	xor rdx, rdx
access_log_reqlen:
	mov al, [rsi+rdx]
	test al, al
	jz access_log_reqwrite
	cmp al, 13
	je access_log_reqwrite
	cmp al, 10
	je access_log_reqwrite
	inc rdx
	cmp rdx, 1024
	jb access_log_reqlen
access_log_reqwrite:
	mov rcx, rdx
	rep movsb

	mov rsi, log_quote2
	mov rcx, 2
	rep movsb

	mov rax, [logStatus]
	call format_uint
	add rdi, rcx

	mov byte [rdi], 10
	inc rdi

	;; emit the whole line with a single write so concurrent children
	;; cannot interleave their access-log lines
	lea rsi, [accessLogBuf]
	mov rdx, rdi
	sub rdx, rsi
	mov rax, SYS_WRITE
	mov rdi, 2
	syscall
access_log_ret:
	ret

;; ---------------------------------------------------------------
;; format_uint: write rax as decimal digits at [rdi]
;;   returns digit count in rcx. Preserves rbx, rdi, r9.
;; ---------------------------------------------------------------
format_uint:
	push rbx
	mov rbx, rdi
	xor rcx, rcx
	mov r10, 10
	test rax, rax
	jnz format_uint_digits
	mov byte [rbx], '0'
	mov rcx, 1
	pop rbx
	ret
format_uint_digits:
	xor rdx, rdx
	div r10
	add dl, '0'
	push rdx
	inc rcx
	test rax, rax
	jnz format_uint_digits
	xor r8, r8
format_uint_store:
	pop rdx
	mov [rbx+r8], dl
	inc r8
	cmp r8, rcx
	jb format_uint_store
	pop rbx
	ret

;; ---------------------------------------------------------------
;; send_static_headers: send 200 headers for the currently open
;;   static file: Content-Type from path extension, Content-Length
;;   from fstat clamped to max_static_file_size.
;;   Uses r13 (client fd), [fd], [staticPathPtr], [max_static_file_size].
;;   Preserves rbx, rbp, r12-r15.
;; ---------------------------------------------------------------
send_static_headers:
	push rbx

	;; find extension: last '.' after the last '/'
	mov rsi, [staticPathPtr]
	xor r8, r8
ssp_ext_scan:
	movzx eax, byte [rsi]
	test al, al
	jz ssp_ext_done
	cmp al, '/'
	je ssp_ext_slash
	cmp al, '.'
	jne ssp_ext_next
	mov r8, rsi
	jmp ssp_ext_next
ssp_ext_slash:
	xor r8, r8
ssp_ext_next:
	inc rsi
	jmp ssp_ext_scan
ssp_ext_done:

	;; pick content type from mime_table (default octet-stream)
	lea r9, [mime_default]
	mov r10, mime_default_len
	test r8, r8
	jz ssp_mime_done
	lea r11, [mime_table]
ssp_mime_loop:
	mov rdi, [r11]
	test rdi, rdi
	jz ssp_mime_done
	mov rsi, r8
ssp_mime_cmp:
	mov al, [rsi]
	cmp al, [rdi]
	jne ssp_mime_next
	test al, al
	jz ssp_mime_hit
	inc rsi
	inc rdi
	jmp ssp_mime_cmp
ssp_mime_next:
	add r11, 24
	jmp ssp_mime_loop
ssp_mime_hit:
	mov r9, [r11+8]
	mov r10, [r11+16]
ssp_mime_done:

	;; file size -> Content-Length, or 503 when over max_static_file_size
	mov rax, SYS_FSTAT
	mov rdi, [fd]
	lea rsi, [statBuff]
	syscall
	test rax, rax
	js ssp_fallback
	mov rbx, qword [statBuff+48] ;; st_size
	mov rax, [max_static_file_size]
	test rax, rax
	jz ssp_size_ok
	cmp rbx, rax
	ja ssp_too_large
ssp_size_ok:
	mov [staticFileSize], rbx

	;; successful, fully framed static response can stay alive
	mov al, [requestKeepAlive]
	mov [responseKeepAlive], al

	lea rdi, [staticHeaderBuf]
	mov rsi, hdr_status_ok
	mov rcx, hdr_status_ok_len
	rep movsb
	mov rsi, hdr_content_type
	mov rcx, hdr_content_type_len
	rep movsb
	mov rsi, r9
	mov rcx, r10
	rep movsb
	mov byte [rdi], 13
	mov byte [rdi+1], 10
	add rdi, 2
	mov rsi, hdr_security_headers
	mov rcx, hdr_security_headers_len
	rep movsb
	mov rsi, hdr_content_length
	mov rcx, hdr_content_length_len
	rep movsb
	mov rax, rbx
	call format_uint
	add rdi, rcx
	mov byte [rdi], 13
	mov byte [rdi+1], 10
	add rdi, 2
	cmp byte [responseKeepAlive], 1
	je ssp_conn_keepalive
	mov rsi, hdr_connection_close
	mov rcx, hdr_connection_close_len
	jmp ssp_conn_copy
ssp_conn_keepalive:
	mov rsi, hdr_connection_keepalive
	mov rcx, hdr_connection_keepalive_len
ssp_conn_copy:
	rep movsb

	lea rsi, [staticHeaderBuf]
	mov rdx, rdi
	sub rdx, rsi
	mov rdi, r13
	call write_full
	xor rax, rax
	pop rbx
	ret

ssp_too_large:
	;; file is larger than the configured limit: do not send a partial file
	mov qword [logStatus], 503
	mov rdi, r13
	lea rsi, [http_503_header]
	mov rdx, http_503_header_len
	call write_full
	mov rdi, r13
	lea rsi, [err_static_too_large_msg]
	mov rdx, err_static_too_large_msg_len
	call write_full
	mov rax, 1
	pop rbx
	ret

ssp_fallback:
	;; fstat failed: send the old header without Content-Length
	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, http_html_header
	mov rdx, http_html_header_len
	syscall
	xor rax, rax
	pop rbx
	ret

;; ---------------------------------------------------------------
;; read_full: read exactly rdx bytes from fd rdi into rsi
;;   returns rax = number of bytes actually read (short on EOF/error)
;; ---------------------------------------------------------------
read_full:
	push rbx
	push r12
	push r13
	push r14
	mov r12, rdi          ;; fd
	mov r13, rsi          ;; buffer
	mov r14, rdx          ;; remaining
	mov rbx, rdx          ;; original count
read_full_loop:
	test r14, r14
	jz read_full_done
	mov rax, SYS_READ
	mov rdi, r12
	mov rsi, r13
	mov rdx, r14
	syscall
	test rax, rax
	jg read_full_got
	cmp rax, -4 ;; EINTR: retry
	je read_full_loop
	mov [readFullErr], rax ;; 0 = EOF, <0 = error (e.g. -EAGAIN timeout)
	jmp read_full_done
read_full_got:
	add r13, rax
	sub r14, rax
	jmp read_full_loop
read_full_done:
	mov rax, rbx
	sub rax, r14
	pop r14
	pop r13
	pop r12
	pop rbx
	ret

;; ---------------------------------------------------------------
;; write_full: write rdx bytes from rsi to fd rdi
;;   returns rax = number of bytes actually written
;; ---------------------------------------------------------------
write_full:
	push rbx
	push r12
	push r13
	push r14
	mov r12, rdi          ;; fd
	mov r13, rsi          ;; buffer
	mov r14, rdx          ;; remaining
	mov rbx, rdx          ;; original count
write_full_loop:
	test r14, r14
	jz write_full_done
	mov rax, SYS_WRITE
	mov rdi, r12
	mov rsi, r13
	mov rdx, r14
	syscall
	test rax, rax
	jle write_full_done
	add r13, rax
	sub r14, rax
	jmp write_full_loop
write_full_done:
	mov rax, rbx
	sub rax, r14
	pop r14
	pop r13
	pop r12
	pop rbx
	ret

;; ---------------------------------------------------------------
;; parse_uint: parse a decimal number at rsi
;;   returns rax = value, rsi advanced past the last digit
;; ---------------------------------------------------------------
parse_uint:
	xor rax, rax
parse_uint_loop:
	movzx rcx, byte [rsi]
	cmp cl, '0'
	jb parse_uint_done
	cmp cl, '9'
	ja parse_uint_done
	imul rax, rax, 10
	sub rcx, '0'
	add rax, rcx
	inc rsi
	jmp parse_uint_loop
parse_uint_done:
	ret

;; ---------------------------------------------------------------
;; validate_request_line: strict "METHOD SP target SP HTTP/1.x CRLF".
;;   Sets requestHttp11. Returns rax=0 ok, 1 bad. Preserves rbx/rbp/r12-r15.
;; ---------------------------------------------------------------
validate_request_line:
	push rbx
	push r12
	push r13
	push r14
	push r15

	lea r12, [rawRequestBuf]
	mov r13, r12
vrt_method_loop:
	mov al, [r13]
	test al, al
	jz vrt_bad
	cmp al, 32
	je vrt_method_end
	cmp al, 'A'
	jb vrt_bad
	cmp al, 'Z'
	ja vrt_bad
	inc r13
	jmp vrt_method_loop
vrt_method_end:
	mov rax, r13
	sub rax, r12
	test rax, rax
	jz vrt_bad
	cmp rax, 15
	ja vrt_bad
	mov [methodLen], rax
	lea rdi, [methodBuf]
	mov rsi, r12
	mov rcx, rax
	rep movsb
	mov byte [methodBuf+rax], 0
	inc r13                         ;; target start
	mov r14, r13
vrt_target_loop:
	mov al, [r13]
	test al, al
	jz vrt_bad
	cmp al, 32
	je vrt_target_end
	cmp al, 21
	jb vrt_bad
	cmp al, 127
	je vrt_bad
	inc r13
	jmp vrt_target_loop
vrt_target_end:
	cmp r13, r14
	je vrt_bad
	mov [requestTargetPtr], r14
	mov rax, r13
	sub rax, r14
	mov [requestTargetLen], rax
	mov al, [r14]
	cmp al, '/'
	je vrt_version
	cmp al, 'h'                    ;; absolute-form http://...
	jne vrt_bad
vrt_version:
	inc r13
	lea rdi, [r13]
	lea rsi, [lit_http11]
	mov rcx, 8
	mov rdx, 8
	call str_eq
	test rax, rax
	jnz vrt_v11
	lea rdi, [r13]
	lea rsi, [lit_http10]
	mov rcx, 8
	mov rdx, 8
	call str_eq
	test rax, rax
	jnz vrt_v10
	jmp vrt_bad
vrt_v11:
	mov byte [requestHttp11], 1
	jmp vrt_check_crlf
vrt_v10:
	mov byte [requestHttp11], 0
vrt_check_crlf:
	cmp byte [r13+8], 13
	jne vrt_bad
	cmp byte [r13+9], 10
	jne vrt_bad
	xor rax, rax
	jmp vrt_done
vrt_bad:
	mov rax, 1
vrt_done:
	pop r15
	pop r14
	pop r13
	pop r12
	pop rbx
	ret

;; ---------------------------------------------------------------
;; parse_request_headers: scan header lines, validate Host,
;;   Content-Length, Transfer-Encoding, Connection; reject
;;   duplicate/smuggling combinations.
;;   Returns rax=0 ok, 1 bad request, 2 payload too large.
;;   Preserves rbx/rbp/r12-r15.
;; ---------------------------------------------------------------
parse_request_headers:
	push rbx
	push rbp
	push r12
	push r13
	push r14
	push r15

	mov byte [hostCount], 0
	mov byte [contentLengthPresent], 0
	mov qword [contentLengthVal], 0
	mov byte [transferChunked], 0
	mov byte [contentTypePresent], 0
	mov qword [contentTypeLen], 0
	mov al, [requestHttp11]
	mov [requestKeepAlive], al

	lea r12, [rawRequestBuf]
prh_find_req_lf:
	mov al, [r12]
	test al, al
	jz prh_bad
	cmp al, 10
	je prh_req_lf
	inc r12
	jmp prh_find_req_lf
prh_req_lf:
	inc r12

prh_line_loop:
	mov al, [r12]
	test al, al
	jz prh_bad
	cmp al, 13
	je prh_blank_cr
	cmp al, 10
	je prh_bad
	cmp al, ' '
	je prh_bad                     ;; obs-fold rejected
	cmp al, 9
	je prh_bad

	;; find ':' -> r14 (name end)
	mov r13, r12
prh_name_scan:
	mov al, [r13]
	test al, al
	jz prh_bad
	cmp al, ':'
	je prh_colon
	cmp al, 13
	je prh_bad
	cmp al, 10
	je prh_bad
	cmp al, 0x21
	jb prh_bad
	cmp al, 0x7e
	ja prh_bad
	inc r13
	jmp prh_name_scan

prh_colon:
	mov r14, r13                   ;; name end
	lea rbx, [r13+1]               ;; value start
prh_vskip:
	mov al, [rbx]
	cmp al, ' '
	je prh_vskip_inc
	cmp al, 9
	je prh_vskip_inc
	jmp prh_vscan_start
prh_vskip_inc:
	inc rbx
	jmp prh_vskip

prh_vscan_start:
	mov r15, rbx                   ;; value start
prh_vscan:
	mov al, [r15]
	test al, al
	jz prh_bad
	cmp al, 13
	je prh_vend
	cmp al, 10
	je prh_bad
	cmp al, 0x20
	jb prh_bad
	inc r15
	jmp prh_vscan
prh_vend:
	cmp byte [r15+1], 10
	jne prh_bad

	;; trim trailing spaces/tabs of the value
prh_vtrim:
	cmp r15, rbx
	jbe prh_vtrim_done
	mov al, [r15-1]
	cmp al, ' '
	je prh_vtrim_dec
	cmp al, 9
	je prh_vtrim_dec
	jmp prh_vtrim_done
prh_vtrim_dec:
	dec r15
	jmp prh_vtrim
prh_vtrim_done:

	;; Host
	mov rdi, r12
	mov rsi, r14
	lea rdx, [key_host]
	mov rcx, key_host_len
	call hdr_name_eq
	test rax, rax
	jnz prh_host

	;; Content-Length
	mov rdi, r12
	mov rsi, r14
	lea rdx, [key_content_length]
	mov rcx, key_content_length_len
	call hdr_name_eq
	test rax, rax
	jnz prh_cl

	;; Transfer-Encoding
	mov rdi, r12
	mov rsi, r14
	lea rdx, [key_transfer_encoding]
	mov rcx, key_transfer_encoding_len
	call hdr_name_eq
	test rax, rax
	jnz prh_te

	;; Content-Type
	mov rdi, r12
	mov rsi, r14
	lea rdx, [key_content_type]
	mov rcx, key_content_type_len
	call hdr_name_eq
	test rax, rax
	jnz prh_ct

	;; Connection
	mov rdi, r12
	mov rsi, r14
	lea rdx, [key_connection]
	mov rcx, key_connection_len
	call hdr_name_eq
	test rax, rax
	jnz prh_conn
	jmp prh_advance

prh_host:
	inc byte [hostCount]
	cmp byte [hostCount], 1
	ja prh_bad
	mov rcx, r15
	sub rcx, rbx
	test rcx, rcx
	jz prh_bad
	cmp rcx, 255
	ja prh_bad
	mov rsi, rbx
prh_host_loop:
	test rcx, rcx
	jz prh_advance
	mov al, [rsi]
	cmp al, 0x21
	jb prh_bad
	cmp al, 0x7e
	ja prh_bad
	cmp al, '/'
	je prh_bad
	cmp al, 92
	je prh_bad
	cmp al, '@'
	je prh_bad
	cmp al, ','
	je prh_bad
	cmp al, ';'
	je prh_bad
	inc rsi
	dec rcx
	jmp prh_host_loop

prh_cl:
	cmp byte [contentLengthPresent], 1
	je prh_bad
	mov byte [contentLengthPresent], 1
	cmp rbx, r15
	jae prh_bad
	mov rsi, rbx
	xor eax, eax
prh_cl_loop:
	cmp rsi, r15
	jae prh_cl_done
	movzx ecx, byte [rsi]
	cmp cl, '0'
	jb prh_bad
	cmp cl, '9'
	ja prh_bad
	imul rax, rax, 10
	sub rcx, '0'
	add rax, rcx
	cmp rax, [maxRequestBodySize]
	ja prh_too_large
	inc rsi
	jmp prh_cl_loop
prh_cl_done:
	cmp rax, [maxRequestBodySize]
	ja prh_too_large
	mov [contentLengthVal], rax
	jmp prh_advance

prh_te:
	cmp byte [transferChunked], 1
	je prh_bad
	mov rdi, rbx
	mov rsi, r15
	lea rdx, [lit_chunked]
	mov rcx, 7
	call hdr_name_eq
	test rax, rax
	jz prh_bad
	mov byte [transferChunked], 1
	jmp prh_advance

prh_ct:
	cmp byte [contentTypePresent], 1
	je prh_bad
	mov byte [contentTypePresent], 1
	mov rcx, r15
	sub rcx, rbx
	test rcx, rcx
	jz prh_bad
	cmp rcx, 255
	ja prh_bad
	mov [contentTypePtr], rbx
	mov [contentTypeLen], rcx
	jmp prh_advance

prh_conn:
	mov rdi, rbx
	mov rsi, r15
	lea rdx, [lit_close]
	mov rcx, 5
	call hdr_name_eq
	test rax, rax
	jnz prh_conn_close
	mov rdi, rbx
	mov rsi, r15
	lea rdx, [lit_keepalive]
	mov rcx, 10
	call hdr_name_eq
	test rax, rax
	jnz prh_conn_keep
	jmp prh_advance
prh_conn_close:
	mov byte [requestKeepAlive], 0
	jmp prh_advance
prh_conn_keep:
	mov byte [requestKeepAlive], 1

prh_advance:
	;; r15 points at CR LF ending this header line
	lea r12, [r15+2]
	jmp prh_line_loop

prh_blank_cr:
	cmp byte [r12+1], 10
	jne prh_bad
	cmp byte [requestHttp11], 1
	jne prh_host_ok
	cmp byte [hostCount], 1
	jne prh_bad
prh_host_ok:
	cmp byte [transferChunked], 1
	jne prh_ok
	cmp byte [contentLengthPresent], 1
	je prh_bad
prh_ok:
	xor rax, rax
	jmp prh_done
prh_bad:
	mov rax, 1
	jmp prh_done
prh_too_large:
	mov rax, 2
prh_done:
	pop r15
	pop r14
	pop r13
	pop r12
	pop rbp
	pop rbx
	ret

;; ---------------------------------------------------------------
;; conn_read_byte: read one byte from the connection input buffer
;;   (socketResponse) or refill it from client fd r13.
;;   Returns eax = 0..255, or -1 on EOF / timeout / read error.
;; ---------------------------------------------------------------
conn_read_byte:
	mov rax, [connPos]
	cmp rax, [connLen]
	jb conn_read_byte_have
	mov qword [connPos], 0
	mov qword [connLen], 0
conn_read_byte_read:
	mov rax, SYS_READ
	mov rdi, r13
	lea rsi, [socketResponse]
	mov rdx, requestBufSize - 1
	syscall
	cmp rax, -4 ;; EINTR
	je conn_read_byte_read
	test rax, rax
	jle conn_read_byte_eof
	mov [connLen], rax
	mov qword [connPos], 1
	movzx eax, byte [socketResponse]
	ret
conn_read_byte_have:
	lea rsi, [socketResponse]
	movzx eax, byte [rsi+rax]
	inc qword [connPos]
	ret
conn_read_byte_eof:
	mov eax, -1
	ret

;; ---------------------------------------------------------------
;; read_request_body: read/decoded request body (Content-Length or
;;   chunked) into requestBodyBuf up to maxRequestBodySize.
;;   Returns rax = 0 ok, 1 malformed/truncated, 2 too large.
;;   Preserves rbx, rbp, r12, r14 (and r13/r15).
;; ---------------------------------------------------------------
read_request_body:
	push rbx
	push rbp
	push r12
	push r14

	mov qword [requestBodyLen], 0
	cmp byte [transferChunked], 1
	je rrb_chunked
	cmp byte [contentLengthPresent], 1
	jne rrb_ok

	mov rbx, [contentLengthVal]
	test rbx, rbx
	jz rrb_ok

	;; consume body bytes already buffered after the headers first
	mov rax, [connLen]
	cmp rax, [connPos]
	jbe rrb_cl_direct
	sub rax, [connPos]               ;; available bytes
	mov rdx, rax
	cmp rdx, rbx
	jbe rrb_cl_take_ready
	mov rdx, rbx
rrb_cl_take_ready:
	mov rcx, rdx
	lea rsi, [socketResponse]
	add rsi, [connPos]
	lea rdi, [requestBodyBuf]
	rep movsb
	add [connPos], rdx
	sub rbx, rdx
	mov [requestBodyLen], rdx
	test rbx, rbx
	jz rrb_ok

rrb_cl_direct:
	lea rsi, [requestBodyBuf]
	add rsi, [requestBodyLen]
rrb_cl_read_loop:
	mov rax, SYS_READ
	mov rdi, r13
	mov rdx, rbx
	syscall
	cmp rax, -4 ;; EINTR
	je rrb_cl_read_loop
	test rax, rax
	jle rrb_bad
	add rsi, rax
	sub rbx, rax
	add [requestBodyLen], rax
	test rbx, rbx
	jnz rrb_cl_read_loop
	jmp rrb_ok

rrb_chunked:
rrb_chunk_line:
	xor rbx, rbx                     ;; chunk size
	xor r12d, r12d                   ;; hex digit count
	call conn_read_byte
	cmp eax, -1
	je rrb_bad
rrb_chunk_hex:
	mov r14d, eax                    ;; keep the delimiter byte
	call url_hex_nibble
	test eax, eax
	js rrb_chunk_hex_end
	inc r12
	shl rbx, 4
	or rbx, rax
	mov rcx, [maxRequestBodySize]
	sub rcx, [requestBodyLen]
	jb rrb_too_large
	cmp rbx, rcx
	ja rrb_too_large
	call conn_read_byte
	cmp eax, -1
	je rrb_bad
	jmp rrb_chunk_hex
rrb_chunk_hex_end:
	test r12, r12
	jz rrb_bad
	cmp r14d, 13
	je rrb_chunk_line_lf
	cmp r14d, ';'                   ;; optional chunk extension
	je rrb_chunk_ext
	jmp rrb_bad
rrb_chunk_ext:
	call conn_read_byte
	cmp eax, -1
	je rrb_bad
	cmp eax, 13
	jne rrb_chunk_ext
rrb_chunk_line_lf:
	call conn_read_byte
	cmp eax, 10
	jne rrb_bad
	test rbx, rbx
	jz rrb_chunk_trailers
rrb_chunk_data:
	test rbx, rbx
	jz rrb_chunk_data_end
	call conn_read_byte
	cmp eax, -1
	je rrb_bad
	mov rcx, [requestBodyLen]
	cmp rcx, [maxRequestBodySize]
	jae rrb_too_large
	mov [requestBodyBuf+rcx], al
	inc qword [requestBodyLen]
	dec rbx
	jmp rrb_chunk_data
rrb_chunk_data_end:
	call conn_read_byte
	cmp eax, 13
	jne rrb_bad
	call conn_read_byte
	cmp eax, 10
	jne rrb_bad
	jmp rrb_chunk_line

rrb_chunk_trailers:
	mov r12d, 1                      ;; at start of trailer line
	xor rbp, rbp
rrb_chunk_tr_loop:
	call conn_read_byte
	cmp eax, -1
	je rrb_bad
	inc rbp
	cmp rbp, requestBufSize - 1
	ja rrb_bad
	cmp eax, 10                      ;; bare LF not allowed
	je rrb_bad
	cmp eax, 13
	je rrb_chunk_tr_cr
	xor r12d, r12d
	jmp rrb_chunk_tr_loop
rrb_chunk_tr_cr:
	call conn_read_byte
	cmp eax, 10
	jne rrb_bad
	test r12d, r12d
	jnz rrb_ok                      ;; empty line ends trailers
	mov r12d, 1
	jmp rrb_chunk_tr_loop

rrb_ok:
	xor rax, rax
	jmp rrb_ret
rrb_bad:
	mov rax, 1
	jmp rrb_ret
rrb_too_large:
	mov rax, 2
rrb_ret:
	pop r14
	pop r12
	pop rbp
	pop rbx
	ret

;; ---------------------------------------------------------------
;; hdr_name_eq: compare header name [rdi, rsi) with literal rdx/rcx
;;   case-insensitively. Returns rax=1 if equal, else 0.
;;   Preserves r8-r15, rbx, rbp, rdx; clobbers rdi/rsi/rcx/rax.
;; ---------------------------------------------------------------
hdr_name_eq:
	push r8
	mov r8, rsi
	sub r8, rdi
	cmp r8, rcx
	jne hdr_name_eq_no
	mov rsi, rdx
	mov rcx, r8
hdr_name_eq_loop:
	test rcx, rcx
	jz hdr_name_eq_yes
	mov al, [rdi]
	mov ah, [rsi]
	cmp al, 'a'
	jb hdr_name_eq_u1
	cmp al, 'z'
	ja hdr_name_eq_u1
	sub al, 32
hdr_name_eq_u1:
	cmp ah, 'a'
	jb hdr_name_eq_u2
	cmp ah, 'z'
	ja hdr_name_eq_u2
	sub ah, 32
hdr_name_eq_u2:
	cmp al, ah
	jne hdr_name_eq_no
	inc rdi
	inc rsi
	dec rcx
	jmp hdr_name_eq_loop
hdr_name_eq_yes:
	pop r8
	mov rax, 1
	ret
hdr_name_eq_no:
	pop r8
	xor rax, rax
	ret

;; ---------------------------------------------------------------
;; str_eq: compare [rdi,rdi+rcx) with [rsi,rsi+rdx)
;;   returns rax = 1 if equal, else 0
;; ---------------------------------------------------------------
str_eq:
	cmp rcx, rdx
	jne str_eq_no
	push rbx
	mov rbx, rcx
	test rbx, rbx
	jz str_eq_yes_pop
str_eq_loop:
	mov al, [rdi]
	cmp al, [rsi]
	jne str_eq_no_pop
	inc rdi
	inc rsi
	dec rbx
	jnz str_eq_loop
str_eq_yes_pop:
	pop rbx
	mov rax, 1
	ret
str_eq_no_pop:
	pop rbx
str_eq_no:
	xor rax, rax
	ret

;; ---------------------------------------------------------------
;; php_read_cgi: read all FastCGI response records from fd r15,
;;   strip record headers/padding and append STDOUT content to
;;   phpCgiBuf. Stops on FCGI_END_REQUEST or EOF.
;;   Sets phpCgiLen and phpOverflow.
;; ---------------------------------------------------------------
php_read_cgi:
	push rbx
	push r12
	push r13
	push r14
	push rbp

	mov qword [phpCgiLen], 0
	mov byte [phpOverflow], 0
	mov byte [phpReadErr], 0
	mov qword [readFullErr], 0

php_cgi_loop:
	;; read the 8-byte FastCGI record header
	mov qword [readFullErr], 0
	mov rdi, r15
	lea rsi, [phpRecHdr]
	mov rdx, 8
	call read_full
	cmp rax, 8
	je php_cgi_hdr_ok
	mov rax, [readFullErr]
	cmp rax, -11 ;; EAGAIN / EWOULDBLOCK (SO_RCVTIMEO expired)
	je php_cgi_timeout
	cmp rax, 0
	jne php_cgi_error
	cmp qword [phpCgiLen], 0
	je php_cgi_error
	jmp php_cgi_done
php_cgi_hdr_ok:

	;; content length = big-endian 16-bit at offset 4
	movzx r12d, byte [phpRecHdr+4]
	shl r12d, 8
	movzx eax, byte [phpRecHdr+5]
	or r12d, eax
	movzx r13d, byte [phpRecHdr+6]   ;; padding length
	movzx ebx, byte [phpRecHdr+1]    ;; record type

	cmp ebx, 3                       ;; FCGI_END_REQUEST
	je php_cgi_done

	;; read the record content (max FCGI record fits phpRecBuf)
	mov qword [readFullErr], 0
	mov rdi, r15
	lea rsi, [phpRecBuf]
	mov rdx, r12
	call read_full
	cmp rax, r12
	je php_cgi_content_ok
	mov rax, [readFullErr]
	cmp rax, -11
	je php_cgi_timeout
	jmp php_cgi_error
php_cgi_content_ok:
	mov r14, rax                     ;; bytes actually read

	;; only STDOUT (type 6) contributes to the CGI stream
	cmp ebx, 6
	jne php_cgi_skip_pad

	;; append to phpCgiBuf, bounded by phpCgiBufSize
	mov rcx, [phpCgiLen]
	lea rdi, [phpCgiBuf]
	add rdi, rcx
	lea rsi, [phpRecBuf]
	mov rbx, r14
	mov rax, phpCgiBufSize
	sub rax, rcx
	cmp rbx, rax
	jbe php_cgi_copy
	mov rbx, rax
	mov byte [phpOverflow], 1
php_cgi_copy:
	test rbx, rbx
	jz php_cgi_skip_pad
	mov rcx, rbx
	rep movsb
	add [phpCgiLen], rbx

php_cgi_skip_pad:
	;; discard any record padding
	test r13d, r13d
	jz php_cgi_loop
	mov qword [readFullErr], 0
	mov rdi, r15
	lea rsi, [phpRecBuf]
	mov rdx, r13
	call read_full
	cmp rax, r13
	je php_cgi_loop
	mov rax, [readFullErr]
	cmp rax, -11
	je php_cgi_timeout
	jmp php_cgi_error

php_cgi_timeout:
	mov byte [phpReadErr], 1
	jmp php_cgi_done

php_cgi_error:
	mov byte [phpReadErr], 2

php_cgi_done:
	pop rbp
	pop r14
	pop r13
	pop r12
	pop rbx
	ret

;; ---------------------------------------------------------------
;; load_config: parse server.conf into the response size limits.
;;   Missing file or unknown keys keep the built-in defaults.
;; ---------------------------------------------------------------
load_config:
	push rbx
	push r12
	push r13
	push r14

	;; config is parsed only once (main restarts on every request)
	cmp byte [configLoaded], 1
	je load_config_ret
	mov byte [configLoaded], 1

	;; open server.conf
	mov rax, SYS_OPEN
	lea rdi, [configPath]
	xor rsi, rsi
	xor rdx, rdx
	syscall
	test rax, rax
	js load_config_ret
	mov r12, rax                     ;; fd

	mov rax, SYS_READ
	mov rdi, r12
	lea rsi, [configBuf]
	mov rdx, configBufSize - 1
	syscall
	mov r13, rax                     ;; bytes read

	mov rax, SYS_CLOSE
	mov rdi, r12
	syscall

	test r13, r13
	jle load_config_ret
	lea rdi, [configBuf]
	mov byte [rdi+r13], 0            ;; null terminate

	lea rsi, [configBuf]

load_config_line:
	movzx eax, byte [rsi]
	test al, al
	jz load_config_ret
	cmp al, 10
	je load_config_nl
	cmp al, 13
	je load_config_nl
	cmp al, ' '
	je load_config_skip
	cmp al, 9
	je load_config_skip
	cmp al, '#'
	je load_config_to_eol
	jmp load_config_parse

load_config_skip:
	inc rsi
	jmp load_config_line

load_config_nl:
	inc rsi
	jmp load_config_line

load_config_parse:
	mov [cfgKeyPtr], rsi             ;; rsi = key start

load_config_find_eq:
	movzx eax, byte [rsi]
	test al, al
	jz load_config_ret
	cmp al, 10
	je load_config_nl
	cmp al, 13
	je load_config_nl
	cmp al, '='
	je load_config_have_eq
	inc rsi
	jmp load_config_find_eq

load_config_have_eq:
	mov rax, rsi
	sub rax, [cfgKeyPtr]             ;; key length

load_config_trim:
	test rax, rax
	jz load_config_trim_done
	mov rcx, [cfgKeyPtr]
	movzx edx, byte [rcx+rax-1]
	cmp dl, ' '
	je load_config_trim_dec
	cmp dl, 9
	je load_config_trim_dec
	jmp load_config_trim_done
load_config_trim_dec:
	dec rax
	jmp load_config_trim
load_config_trim_done:
	mov [cfgKeyLen], rax

	inc rsi                          ;; past '='
load_config_val_skip:
	movzx eax, byte [rsi]
	cmp al, ' '
	je load_config_val_inc
	cmp al, 9
	je load_config_val_inc
	jmp load_config_val
load_config_val_inc:
	inc rsi
	jmp load_config_val_skip

load_config_val:
	mov [cfgValPtr], rsi

	;; docroot takes a string path value, not a number
	mov rdi, [cfgKeyPtr]
	mov rcx, [cfgKeyLen]
	lea rsi, [key_docroot]
	mov rdx, key_docroot_len
	call str_eq
	test rax, rax
	jnz load_config_docroot

	;; fpm_socket takes a string path value, not a number
	mov rdi, [cfgKeyPtr]
	mov rcx, [cfgKeyLen]
	lea rsi, [key_fpm_socket]
	mov rdx, key_fpm_socket_len
	call str_eq
	test rax, rax
	jnz load_config_fpm_socket

	mov rsi, [cfgValPtr]
	movzx eax, byte [rsi]
	cmp al, '0'
	jb load_config_no_value
	cmp al, '9'
	ja load_config_no_value
	call parse_uint
	mov [cfgValNum], rax
	mov [cfgCursor], rsi             ;; resume point after the digits

	;; match key against known names
	mov rdi, [cfgKeyPtr]
	mov rcx, [cfgKeyLen]
	lea rsi, [key_php]
	mov rdx, key_php_len
	call str_eq
	test rax, rax
	jz load_config_try_static
	mov rax, [cfgValNum]
	mov [max_php_response_size], rax
	jmp load_config_store_done

load_config_try_static:
	mov rdi, [cfgKeyPtr]
	mov rcx, [cfgKeyLen]
	lea rsi, [key_static]
	mov rdx, key_static_len
	call str_eq
	test rax, rax
	jz load_config_try_exec
	mov rax, [cfgValNum]
	mov [max_static_file_size], rax
	jmp load_config_store_done

load_config_try_exec:
	mov rdi, [cfgKeyPtr]
	mov rcx, [cfgKeyLen]
	lea rsi, [key_exec]
	mov rdx, key_exec_len
	call str_eq
	test rax, rax
	jz load_config_try_port
	mov rax, [cfgValNum]
	mov [max_exec_output_size], rax
	jmp load_config_store_done

load_config_try_port:
	mov rdi, [cfgKeyPtr]
	mov rcx, [cfgKeyLen]
	lea rsi, [key_port]
	mov rdx, key_port_len
	call str_eq
	test rax, rax
	jz load_config_try_client_timeout
	mov rax, [cfgValNum]
	cmp rax, 1
	jb load_config_store_done
	cmp rax, 65535
	ja load_config_store_done
	mov [listen_port], rax
	mov rcx, rax
	shr rcx, 8
	mov byte [address+2], cl ;; big-endian high byte
	mov byte [address+3], al ;; big-endian low byte
	jmp load_config_store_done

load_config_try_client_timeout:
	mov rdi, [cfgKeyPtr]
	mov rcx, [cfgKeyLen]
	lea rsi, [key_client_timeout]
	mov rdx, key_client_timeout_len
	call str_eq
	test rax, rax
	jz load_config_try_fpm_timeout
	mov rax, [cfgValNum]
	cmp rax, 1
	jb load_config_store_done
	cmp rax, 86400
	ja load_config_store_done
	mov [client_timeout_tv], rax
	jmp load_config_store_done

load_config_try_fpm_timeout:
	mov rdi, [cfgKeyPtr]
	mov rcx, [cfgKeyLen]
	lea rsi, [key_fpm_timeout]
	mov rdx, key_fpm_timeout_len
	call str_eq
	test rax, rax
	jz load_config_try_exec_timeout
	mov rax, [cfgValNum]
	cmp rax, 1
	jb load_config_store_done
	cmp rax, 86400
	ja load_config_store_done
	mov [fpm_timeout_tv], rax
	jmp load_config_store_done

load_config_try_exec_timeout:
	mov rdi, [cfgKeyPtr]
	mov rcx, [cfgKeyLen]
	lea rsi, [key_exec_timeout]
	mov rdx, key_exec_timeout_len
	call str_eq
	test rax, rax
	jz load_config_try_max_body
	mov rax, [cfgValNum]
	cmp rax, 1
	jb load_config_store_done
	cmp rax, 3600000
	ja load_config_store_done
	mov [exec_read_timeout_ms], rax
	jmp load_config_store_done

load_config_try_max_body:
	mov rdi, [cfgKeyPtr]
	mov rcx, [cfgKeyLen]
	lea rsi, [key_max_request_body]
	mov rdx, key_max_request_body_len
	call str_eq
	test rax, rax
	jz load_config_try_max_header
	mov rax, [cfgValNum]
	cmp rax, 1048576
	ja load_config_store_done
	mov [maxRequestBodySize], rax
	jmp load_config_store_done

load_config_try_max_header:
	mov rdi, [cfgKeyPtr]
	mov rcx, [cfgKeyLen]
	lea rsi, [key_max_request_header]
	mov rdx, key_max_request_header_len
	call str_eq
	test rax, rax
	jz load_config_store_done
	mov rax, [cfgValNum]
	cmp rax, requestBufSize - 1
	ja load_config_store_done
	mov [maxRequestHeaderSize], rax
	jmp load_config_store_done

;; parse fpm_socket=/path (unix socket, max 107 chars, must start with '/')
load_config_fpm_socket:
	mov rsi, [cfgValPtr]
	xor rcx, rcx
load_config_fpm_socket_scan:
	movzx eax, byte [rsi+rcx]
	test al, al
	jz load_config_fpm_socket_end
	cmp al, 13
	je load_config_fpm_socket_end
	cmp al, 10
	je load_config_fpm_socket_end
	cmp al, ' '
	je load_config_fpm_socket_end
	cmp al, 9
	je load_config_fpm_socket_end
	cmp al, '#'
	je load_config_fpm_socket_end
	cmp rcx, 107
	jae load_config_fpm_socket_too_long
	inc rcx
	jmp load_config_fpm_socket_scan
load_config_fpm_socket_too_long:
	lea r10, [rsi+rcx]
	mov [cfgCursor], r10
	jmp load_config_store_done
load_config_fpm_socket_end:
	lea r10, [rsi+rcx]
	mov [cfgCursor], r10
	test rcx, rcx
	jz load_config_store_done
	cmp byte [rsi], '/'
	jne load_config_store_done
	mov r8, rsi
	mov r9, rcx
	lea rdi, [fpm_socket_custom]
	xor eax, eax
	mov rcx, 110
	rep stosb
	mov byte [fpm_socket_custom], 1
	lea rdi, [fpm_socket_custom+2]
	mov rsi, r8
	mov rcx, r9
	rep movsb
	lea rax, [fpm_socket_custom]
	mov [fpmSockets], rax
	jmp load_config_store_done

;; parse docroot=/path/ (max 99 chars, must start with '/')
load_config_docroot:
	mov rsi, [cfgValPtr]
	xor rcx, rcx
load_config_docroot_scan:
	movzx eax, byte [rsi+rcx]
	test al, al
	jz load_config_docroot_end
	cmp al, 13
	je load_config_docroot_end
	cmp al, 10
	je load_config_docroot_end
	cmp al, ' '
	je load_config_docroot_end
	cmp al, 9
	je load_config_docroot_end
	cmp al, '#'
	je load_config_docroot_end
	inc rcx
	cmp rcx, 100
	jb load_config_docroot_scan
	;; too long: ignore this value
	lea r10, [rsi+rcx]
	mov [cfgCursor], r10
	jmp load_config_store_done
load_config_docroot_end:
	lea r10, [rsi+rcx]
	mov [cfgCursor], r10
	test rcx, rcx
	jz load_config_store_done
	cmp byte [rsi], '/'
	jne load_config_store_done
	lea rdi, [docrootPath]
	mov r9, rcx
	rep movsb
	cmp byte [rdi-1], '/'
	je load_config_docroot_slash_ok
	mov byte [rdi], '/'
	inc rdi
	inc r9
load_config_docroot_slash_ok:
	mov byte [rdi], 0
	mov [docrootLen], r9
	jmp load_config_store_done

load_config_no_value:
	mov [cfgCursor], rsi
load_config_store_done:
	mov rsi, [cfgCursor]             ;; restore cursor after the value
load_config_to_eol:
	movzx eax, byte [rsi]
	test al, al
	jz load_config_ret
	cmp al, 10
	je load_config_nl
	cmp al, 13
	je load_config_nl
	inc rsi
	jmp load_config_to_eol

load_config_ret:
	pop r14
	pop r13
	pop r12
	pop rbx
	ret

;; ---------------------------------------------------------------
;; init_docroot: set docrootPath to built-in default when server.conf
;;   did not specify "docroot", then build the index file paths.
;; ---------------------------------------------------------------
init_docroot:
	cmp qword [docrootLen], 0
	jne init_docroot_build
	lea rsi, [default_docroot]
	lea rdi, [docrootPath]
	mov rcx, default_docroot_len
	rep movsb
	mov byte [rdi], 0
	mov qword [docrootLen], default_docroot_len

init_docroot_build:
	;; indexHtmlPath = docroot + "index.html"
	lea rsi, [docrootPath]
	lea rdi, [indexHtmlPath]
	mov rcx, [docrootLen]
	rep movsb
	lea rsi, [index_html_name]
	mov rcx, 11 ;; "index.html" + null
	rep movsb

	;; indexPhpPath = docroot + "index.php"
	lea rsi, [docrootPath]
	lea rdi, [indexPhpPath]
	mov rcx, [docrootLen]
	rep movsb
	lea rsi, [index_php_name]
	mov rcx, 10 ;; "index.php" + null
	rep movsb

	mov rax, [docrootLen]
	add rax, 9 ;; "index.php" length
	mov [indexPhpPathLen], rax
	ret

;; ---------------------------------------------------------------
;; open_docroot_fd: open the configured document root once for
;;   component-wise symlink checks (O_DIRECTORY|O_CLOEXEC).
;; ---------------------------------------------------------------
open_docroot_fd:
	mov rax, SYS_OPEN
	lea rdi, [docrootPath]
	mov rsi, 0x90000                 ;; O_RDONLY|O_DIRECTORY|O_CLOEXEC
	xor rdx, rdx
	syscall
	test rax, rax
	js open_docroot_fd_fail
	mov [docrootFd], rax
	ret
open_docroot_fd_fail:
	mov qword [docrootFd], -1
	ret

;; ---------------------------------------------------------------
;; check_no_symlink: walk normalizedPathBuf component by component
;;   relative to docrootFd using openat(..., O_NOFOLLOW). Returns
;;   rax = 1 when a symlink is encountered, else 0.
;; ---------------------------------------------------------------
check_no_symlink:
	push rbx
	push rbp
	push r12
	push r13
	push r14
	push r15

	mov r15, [docrootFd]
	test r15, r15
	js cns_ok
	mov r12, [normalizedPathLen]
	test r12, r12
	jz cns_ok
	lea r13, [normalizedPathBuf]      ;; current segment start
	lea r14, [normalizedPathBuf]
	add r14, r12                      ;; end of path

cns_seg_loop:
	cmp r13, r14
	jae cns_ok
	mov rbx, r13
cns_find_end:
	cmp rbx, r14
	jae cns_found_end
	cmp byte [rbx], '/'
	je cns_found_end
	inc rbx
	jmp cns_find_end
cns_found_end:
	;; temporarily terminate this component in place
	mov byte [rbx], 0
	;; intermediate components must be directories
	mov rdx, 0xA0800                  ;; O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK
	cmp rbx, r14
	jae cns_flags_ready
	mov rdx, 0xB0000                  ;; + O_DIRECTORY
cns_flags_ready:
	mov rax, 257                      ;; SYS_OPENAT
	mov rdi, r15
	mov rsi, r13
	xor r10, r10
	syscall
	cmp rax, -40                      ;; ELOOP: symlink
	je cns_symlink
	test rax, rax
	js cns_other_error
	cmp rbx, r14
	jae cns_final_opened
	;; intermediate directory opened: close old curfd if not docrootFd
	mov r12, rax
	cmp r15, [docrootFd]
	je cns_use_new_fd
	mov rax, SYS_CLOSE
	mov rdi, r15
	syscall
cns_use_new_fd:
	mov r15, r12
	lea r13, [rbx+1]
	jmp cns_seg_loop

cns_final_opened:
	;; close final fd and finish successfully
	mov rdi, rax
	mov rax, SYS_CLOSE
	syscall
	xor r12, r12
	jmp cns_close_cur

cns_symlink:
	mov r12, 1
	jmp cns_close_cur
cns_other_error:
	;; O_NOFOLLOW|O_DIRECTORY on a symlink reports ENOTDIR (-20) on
	;; Linux; treat that like ELOOP and forbid symlinked components.
	cmp rax, -20                     ;; ENOTDIR
	je cns_symlink
	xor r12, r12
cns_close_cur:
	cmp r15, [docrootFd]
	je cns_done
	mov rax, SYS_CLOSE
	mov rdi, r15
	syscall
	jmp cns_done

cns_ok:
	xor r12, r12
cns_done:
	mov rax, r12
	pop r15
	pop r14
	pop r13
	pop r12
	pop rbp
	pop rbx
	ret

;; ---------------------------------------------------------------
;; fcgi_send_param: send one FastCGI PARAMS record (type 4)
;;   rdi = key ptr, rsi = key len (< 128),
;;   r8 = value ptr, r9 = value len
;;   Preserves rbx, rbp, r12-r15 (FastCGI fd in r15).
;; ---------------------------------------------------------------
fcgi_send_param:
	push rdi
	push rsi
	push r8
	push r9

	mov r10, fcgiDynParamBuf
	mov byte [r10], sil              ;; key length (< 128)
	mov rax, r9
	cmp r9, 128
	jae fcgi_sp_long_value
	mov byte [r10+1], al             ;; short value length
	add r10, 2
	jmp fcgi_sp_copy
fcgi_sp_long_value:
	or eax, 0x80000000               ;; 4-byte big-endian length flag
	bswap eax
	mov dword [r10+1], eax
	add r10, 5
fcgi_sp_copy:
	;; copy key
	mov rcx, rsi
	mov rsi, rdi
	mov rdi, r10
	rep movsb
	;; copy value (r8 = source, r9 = length)
	mov rcx, r9
	mov rsi, r8
	rep movsb

	mov r10, fcgiDynParamBuf
	sub rdi, r10                     ;; total content length
	mov r10, rdi

	pop r9
	pop r8
	pop rsi
	pop rdi

	fcgiParamHeaders r15, r10
	fcgiParamsRequest r15, fcgiDynParamBuf, r10
	ret

;; ---------------------------------------------------------------
;; fcgi_send_stdin: send requestBodyBuf as FCGI_STDIN (type 5)
;;   records of at most 65535 bytes, followed by an empty record.
;;   Preserves rbx, rbp, r12-r15 (fd in r15).
;; ---------------------------------------------------------------
fcgi_send_stdin:
	push rbx
	push r12
	push r13

	mov r12, [requestBodyLen]
	lea r13, [requestBodyBuf]
fcgi_ss_loop:
	test r12, r12
	jz fcgi_ss_end
	mov rbx, r12
	cmp rbx, 65535
	jbe fcgi_ss_chunk_ok
	mov rbx, 65535
fcgi_ss_chunk_ok:
	mov byte [paramBuff], 1
	mov byte [paramBuff+1], 5
	mov byte [paramBuff+2], 0
	mov byte [paramBuff+3], 1
	mov rax, rbx
	mov rdx, rax
	shr rdx, 8
	mov byte [paramBuff+4], dl
	mov byte [paramBuff+5], al
	mov byte [paramBuff+6], 0
	mov byte [paramBuff+7], 0
	mov rdi, r15
	lea rsi, [paramBuff]
	mov rdx, 8
	call write_full
	cmp rax, 8
	jne err_sockfpm_conn
	mov rdi, r15
	mov rsi, r13
	mov rdx, rbx
	call write_full
	cmp rax, rbx
	jne err_sockfpm_conn
	add r13, rbx
	sub r12, rbx
	jmp fcgi_ss_loop
fcgi_ss_end:
	mov rdi, r15
	lea rsi, [fcgi_stdin]
	mov rdx, fcgi_stdin_length
	call write_full
	cmp rax, fcgi_stdin_length
	jne err_sockfpm_conn
	pop r13
	pop r12
	pop rbx
	ret

;; ---------------------------------------------------------------
;; fcgi_send_query_string: send QUERY_STRING param (key in rdi/rsi)
;;   extracted from the saved full request URI, or empty.
;; ---------------------------------------------------------------
fcgi_send_query_string:
	push rdi
	push rsi
	mov r8, [requestUriPtr]
	mov r9, [requestUriLen]
	xor rcx, rcx
fcgi_sq_scan:
	cmp rcx, r9
	jae fcgi_sq_none
	cmp byte [r8+rcx], '?'
	je fcgi_sq_found
	inc rcx
	jmp fcgi_sq_scan
fcgi_sq_none:
	lea r8, [empty_string]
	xor r9, r9
	jmp fcgi_sq_send
fcgi_sq_found:
	add r8, rcx
	inc r8                           ;; skip '?'
	sub r9, rcx
	dec r9
fcgi_sq_send:
	pop rsi
	pop rdi
	jmp fcgi_send_param

;; ---------------------------------------------------------------
;; fcgi_send_headers: parse the request headers from socketResponse
;;   and send each as an HTTP_* FastCGI param (e.g. HTTP_HOST,
;;   HTTP_USER_AGENT). Header names are uppercased and '-' -> '_'.
;;   Preserves rbx, r12-r15.
;; ---------------------------------------------------------------
fcgi_send_headers:
	push rbx
	push r12
	push r13
	push r14

	;; skip request line (up to first '\n')
	lea r12, [rawRequestBuf]
fsh_find_req_eol:
	movzx eax, byte [r12]
	test al, al
	jz fsh_done
	cmp al, 10
	je fsh_req_eol_found
	inc r12
	jmp fsh_find_req_eol
fsh_req_eol_found:
	inc r12

fsh_line_loop:
	movzx eax, byte [r12]
	test al, al
	jz fsh_done
	cmp al, 13                    ;; blank line (\r\n) ends headers
	je fsh_done
	cmp al, 10
	je fsh_done

	;; header name = [rbx, ':')
	mov rbx, r12
fsh_name_scan:
	movzx eax, byte [r12]
	test al, al
	jz fsh_done
	cmp al, ':'
	je fsh_name_end
	cmp al, 13
	je fsh_line_advance
	cmp al, 10
	je fsh_line_advance
	inc r12
	jmp fsh_name_scan

fsh_name_end:
	mov rcx, r12
	sub rcx, rbx                  ;; name length
	test rcx, rcx
	jz fsh_line_advance
	cmp rcx, 60
	ja fsh_line_advance

	;; build key "HTTP_" + uppercase(name) with '-' -> '_'
	lea rdi, [hdrKeyBuf]
	mov byte [rdi], 'H'
	mov byte [rdi+1], 'T'
	mov byte [rdi+2], 'T'
	mov byte [rdi+3], 'P'
	mov byte [rdi+4], '_'
	add rdi, 5
	xor r8, r8
fsh_key_loop:
	cmp r8, rcx
	jae fsh_key_done
	movzx eax, byte [rbx+r8]
	cmp al, 'a'
	jb fsh_key_upper
	cmp al, 'z'
	ja fsh_key_upper
	sub al, 32
fsh_key_upper:
	cmp al, '-'
	jne fsh_key_store
	mov al, '_'
fsh_key_store:
	mov [rdi+r8], al
	inc r8
	jmp fsh_key_loop
fsh_key_done:
	mov r13, rcx
	add r13, 5                    ;; key length

	;; skip ':' and leading spaces/tabs of value
	inc r12
fsh_val_skip:
	movzx eax, byte [r12]
	cmp al, ' '
	je fsh_val_inc
	cmp al, 9
	je fsh_val_inc
	jmp fsh_val_start
fsh_val_inc:
	inc r12
	jmp fsh_val_skip

fsh_val_start:
	mov r14, r12
fsh_val_scan:
	movzx eax, byte [r12]
	test al, al
	jz fsh_val_end
	cmp al, 13
	je fsh_val_end
	cmp al, 10
	je fsh_val_end
	inc r12
	jmp fsh_val_scan

fsh_val_end:
	;; value length, trimming trailing spaces/tabs
	mov r9, r12
	sub r9, r14
fsh_val_trim:
	test r9, r9
	jz fsh_val_send
	movzx eax, byte [r14+r9-1]
	cmp al, ' '
	je fsh_val_trim_dec
	cmp al, 9
	je fsh_val_trim_dec
	jmp fsh_val_send
fsh_val_trim_dec:
	dec r9
	jmp fsh_val_trim

fsh_val_send:
	lea rdi, [hdrKeyBuf]
	mov rsi, r13
	mov r8, r14
	call fcgi_send_param

fsh_line_advance:
	movzx eax, byte [r12]
	test al, al
	jz fsh_done
	cmp al, 13
	jne fsh_adv_chk_lf
	inc r12
	movzx eax, byte [r12]
	test al, al
	jz fsh_done
fsh_adv_chk_lf:
	cmp al, 10
	jne fsh_line_loop
	inc r12
	jmp fsh_line_loop

fsh_done:
	pop r14
	pop r13
	pop r12
	pop rbx
	ret

socket_failed:
	lea rsi, [err_socket_msg]
	mov rdx, err_socket_msg_len
	jmp log_error_and_exit

bind_failed:
	lea rsi, [err_bind_msg]
	mov rdx, err_bind_msg_len
	jmp log_error_and_exit

listen_failed:
	lea rsi, [err_listen_msg]
	mov rdx, err_listen_msg_len
	jmp log_error_and_exit

privilege_drop_failed:
	lea rsi, [err_privilege_msg]
	mov rdx, err_privilege_msg_len

log_error_and_exit:
	;; rsi = message, rdx = length; write to stderr and exit 69
	mov rax, SYS_WRITE
	mov rdi, 2
	syscall
exit:	
	mov rax, 60
	mov rdi, 69 ;; exit code 69 is optional code
	syscall

shutdown_exit:
	;; stop accepting new connections and release the listening port
	mov rax, SYS_CLOSE
	mov rdi, r12
	syscall

	;; wait for in-flight connection children to finish
shutdown_wait_children:
	mov rax, SYS_WAIT4
	mov rdi, -1
	xor rsi, rsi
	xor rdx, rdx
	xor r10, r10
	syscall
	cmp rax, 0
	jg shutdown_wait_children
	cmp rax, -4 ;; EINTR: retry
	je shutdown_wait_children

	mov rax, 60
	xor rdi, rdi
	syscall
 
error_400_bad_request:
	;; malformed or unsafe request line
	mov qword [logStatus], 400
	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, http_400_bad_request
	mov rdx, http_400_bad_request_len
	syscall

	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, error400Msg
	mov rdx, error400Msg_len
	syscall
	jmp close

error_405_method_not_allowed:
	;; method not allowed for this resource
	mov qword [logStatus], 405
	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, http_405_header
	mov rdx, http_405_header_len
	syscall

	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, error405Msg
	mov rdx, error405Msg_len
	syscall
	jmp close

error_413_payload_too_large:
	mov qword [logStatus], 413
	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, http_413_header
	mov rdx, http_413_header_len
	syscall

	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, error413Msg
	mov rdx, error413Msg_len
	syscall
	jmp close

error_403_forbidden:
	mov qword [logStatus], 403
	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, http_403_header
	mov rdx, http_403_header_len
	syscall
	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, error403Msg
	mov rdx, error403Msg_len
	syscall
	jmp close

error_404:
	mov qword [logStatus], 404
	;; write HTTP headers
        mov rax, 1
        mov rdi, r13
        mov rsi, http_404_header
        mov rdx, http_404_header_len
        syscall
	
        mov rax, 1
        mov rdi, r13
        mov rsi, error404Msg
        mov rdx, error404Msg_len 
        syscall

	jmp close


err_php_too_large:
	;; PHP/FastCGI response exceeded the configured size limit
	mov qword [logStatus], 503
	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, http_503_header
	mov rdx, http_503_header_len
	syscall

	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, err_php_too_large_msg
	mov rdx, err_php_too_large_msg_len
	syscall
	jmp close

err_php_timeout:
	;; PHP-FPM accepted the request but did not respond in time
	mov qword [logStatus], 504
	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, http_504_header
	mov rdx, http_504_header_len
	syscall

	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, err_php_timeout_msg
	mov rdx, err_php_timeout_msg_len
	syscall
	jmp close

err_php_gateway:
	;; PHP-FPM closed early or sent an invalid FastCGI response
	mov qword [logStatus], 502
	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, http_502_header
	mov rdx, http_502_header_len
	syscall

	mov rax, SYS_WRITE
	mov rdi, r13
	mov rsi, err_php_gateway_msg
	mov rdx, err_php_gateway_msg_len
	syscall
	jmp close

err_sockfpm_conn:

	;; if this was a directory index request, fall back to index.html when fpm is down
	cmp byte [indexFallback], 1
	jne err_sockfpm_plain
	mov rdi, r15           ;; close the unused fpm socket
	mov rax, SYS_CLOSE
	syscall
	mov r15, -1
	open tmp_reqRouteBuff
	test rax, rax
	jl err_sockfpm_plain
	lea rdx, [tmp_reqRouteBuff]
	mov [staticPathPtr], rdx
	jmp handle_requests

err_sockfpm_plain:
	mov qword [logStatus], 502
	;; write HTTP headers
        mov rax, 1
        mov rdi, r13
        mov rsi, http_502_header
        mov rdx, http_502_header_len
        syscall
	
	mov rax, 1
        mov rdi, r13
        mov rsi, err_sockfpm_mssg
        mov rdx, err_sockfpm_mssg_len 
        syscall
	jmp close

segment readable writeable
address:
dw af_inet 
dw 0x901f
dd 0
dq 0

;; --- client address / access log state ---
clientAddr rb 16
clientAddrLen dq 16
remoteAddrBuf rb 64
remoteAddrLen dq 0
hdrKeyBuf rb 80
logStatus dq 0
logNumBuf rb 32
accessLogBuf rb 1200
log_quote1 db 32, 34
log_quote2 db 34, 32
log_nl db 10

;; --- execution support data ---
indexFallback db 0
exec_kind db 0
exec_file_fd dq 0
exec_argv dq rootPathBuff, 0
ldso_path db '/lib64/ld-linux-x86-64.so.2', 0
exec_ldso_argv dq ldso_path, rootPathBuff, 0

;; struct kernel_sigaction: handler = SIG_IGN (1), flags/restorer/mask = 0
sigaction_ignore dq 1, 0, 0, 0

;; shutdown handler with SA_RESTORER (0x04000000) and rt_sigreturn stub
sigaction_shutdown dq shutdown_signal_handler, 0x04000000, shutdown_sigreturn, 0
;; SIGCHLD handler: interrupts accept so the parent reaps finished children
sigaction_sigchld dq sigchld_signal_handler, 0x04000000, shutdown_sigreturn, 0
;; SIG_DFL, used to restore SIGCHLD in connection children
sigaction_default dq 0, 0, 0, 0
shutdownFlag db 0
activeChildren dq 0

;; --- request parsing / body / connection state ---
requestHeaderLen dq 0
requestHttp11 db 1
requestKeepAlive db 0
hostCount db 0
contentLengthPresent db 0
contentLengthVal dq 0
transferChunked db 0
maxRequestBodySize dq 1048576
maxRequestHeaderSize dq requestBufSize - 1
requestBodyLen dq 0
contentTypePtr dq 0
contentTypeLen dq 0
contentTypePresent db 0
connPos dq 0
connLen dq 0
responseKeepAlive db 0
responseLogged db 0
methodBuf rb 16
methodLen dq 0
requestTargetPtr dq 0
requestTargetLen dq 0
isHead db 0
isGet db 0

;; receive timeouts: { tv_sec, tv_usec }
client_timeout_tv dq 10, 0
fpm_timeout_tv dq 30, 0
;; a silent executable is killed after this many milliseconds without output
exec_read_timeout_ms dq 10000
;; optional fpm_socket from server.conf (unix sockaddr: family + path + NUL)
fpm_socket_custom rb 110

;; pollfd struct for executable output: { fd, events, revents }
exec_pollfd dd 0
	dw 1
	dw 0

;; listening port in host byte order (default 8080)
listen_port dq 8080

;; --- configurable response size limits (bytes; 0 = unlimited) ---
max_php_response_size dq 1048576    ;; max PHP/FastCGI response body
max_static_file_size  dq 8388608    ;; max static file served
max_exec_output_size  dq 1048576    ;; max executable/.so output streamed

configPath db 'server.conf', 0
configBufSize = 16384
configLoaded db 0
cfgKeyPtr dq 0
cfgKeyLen dq 0
cfgValPtr dq 0
cfgValNum dq 0
cfgCursor dq 0
key_php db 'max_php_response_size'
key_php_len = $ - key_php
key_static db 'max_static_file_size'
key_static_len = $ - key_static
key_exec db 'max_exec_output_size'
key_exec_len = $ - key_exec
key_port db 'port'
key_port_len = $ - key_port
key_docroot db 'docroot'
key_docroot_len = $ - key_docroot
key_fpm_socket db 'fpm_socket'
key_fpm_socket_len = $ - key_fpm_socket
key_client_timeout db 'client_timeout'
key_client_timeout_len = $ - key_client_timeout
key_fpm_timeout db 'fpm_timeout'
key_fpm_timeout_len = $ - key_fpm_timeout
key_exec_timeout db 'exec_timeout'
key_exec_timeout_len = $ - key_exec_timeout
key_max_request_body db 'max_request_body_size'
key_max_request_body_len = $ - key_max_request_body
key_max_request_header db 'max_request_header_size'
key_max_request_header_len = $ - key_max_request_header
key_server_port db 'SERVER_PORT'
key_server_port_len = $ - key_server_port
key_remote_addr db 'REMOTE_ADDR'
key_remote_addr_len = $ - key_remote_addr

;; --- PHP FastCGI / exec state ---
phpRecHdr rb 8
phpRecBufSize = 65536
phpCgiBufSize = 2097152
phpCgiLen dq 0
phpOverflow db 0
phpReadErr db 0
readFullErr dq 0
phpHdrLen dq 0
phpBodyPtr dq 0
phpBodyLen dq 0
phpStatusPtr dq 0
phpStatusLen dq 0
phpHasContentType db 0

;; --- executable/.so output pipe forwarding ---
exec_pipefd dd 0, 0
exec_child_pid dq 0

staticTotal dq 0
staticFileSize dq 0
staticPathPtr dq 0

hdr_status_ok db 'HTTP/1.1 200 OK',13,10
hdr_status_ok_len = $ - hdr_status_ok
hdr_content_type db 'Content-Type: '
hdr_content_type_len = $ - hdr_content_type
hdr_content_length db 'Content-Length: '
hdr_content_length_len = $ - hdr_content_length
hdr_connection_close db 'Connection: close',13,10,13,10
hdr_connection_close_len = $ - hdr_connection_close
hdr_connection_keepalive db 'Connection: keep-alive',13,10,13,10
hdr_connection_keepalive_len = $ - hdr_connection_keepalive
hdr_connection_close_line db 'Connection: close',13,10
hdr_connection_close_line_len = $ - hdr_connection_close_line
hdr_connection_keepalive_line db 'Connection: keep-alive',13,10
hdr_connection_keepalive_line_len = $ - hdr_connection_keepalive_line
hdr_security_headers:
	db 'X-Content-Type-Options: nosniff',13,10
	db 'X-Frame-Options: DENY',13,10
	db 'Referrer-Policy: no-referrer',13,10
	db "Content-Security-Policy: default-src 'self'",13,10
hdr_security_headers_len = $ - hdr_security_headers
hdr_crlf db 13,10
hdr_default_content_type db 'Content-Type: text/html',13,10
hdr_default_content_type_len = $ - hdr_default_content_type
http_status_prefix db 'HTTP/1.1 '
http_status_prefix_len = $ - http_status_prefix
http_default_status db '200 OK'
http_default_status_len = $ - http_default_status

;; CGI header names recognized when parsing PHP responses
key_status db 'Status'
key_status_len = $ - key_status
key_connection db 'Connection'
key_connection_len = $ - key_connection
key_content_length db 'Content-Length'
key_content_length_len = $ - key_content_length
key_transfer_encoding db 'Transfer-Encoding'
key_transfer_encoding_len = $ - key_transfer_encoding
key_content_type db 'Content-Type'
key_content_type_len = $ - key_content_type
key_host db 'Host'
key_host_len = $ - key_host
lit_http11 db 'HTTP/1.1'
lit_http10 db 'HTTP/1.0'
lit_chunked db 'chunked'
lit_close db 'close'
lit_keepalive db 'keep-alive'

mime_default db 'application/octet-stream'
mime_default_len = $ - mime_default
mime_text_html db 'text/html'
mime_text_html_len = $ - mime_text_html
mime_text_css db 'text/css'
mime_text_css_len = $ - mime_text_css
mime_text_js db 'application/javascript'
mime_text_js_len = $ - mime_text_js
mime_json db 'application/json'
mime_json_len = $ - mime_json
mime_text_plain db 'text/plain'
mime_text_plain_len = $ - mime_text_plain
mime_xml db 'application/xml'
mime_xml_len = $ - mime_xml
mime_svg db 'image/svg+xml'
mime_svg_len = $ - mime_svg
mime_png db 'image/png'
mime_png_len = $ - mime_png
mime_jpeg db 'image/jpeg'
mime_jpeg_len = $ - mime_jpeg
mime_gif db 'image/gif'
mime_gif_len = $ - mime_gif
mime_ico db 'image/x-icon'
mime_ico_len = $ - mime_ico
mime_webp db 'image/webp'
mime_webp_len = $ - mime_webp
mime_wasm db 'application/wasm'
mime_wasm_len = $ - mime_wasm
mime_pdf db 'application/pdf'
mime_pdf_len = $ - mime_pdf

ext_html db '.html',0
ext_htm db '.htm',0
ext_css db '.css',0
ext_js db '.js',0
ext_mjs db '.mjs',0
ext_json db '.json',0
ext_txt db '.txt',0
ext_xml db '.xml',0
ext_svg db '.svg',0
ext_png db '.png',0
ext_jpg db '.jpg',0
ext_jpeg db '.jpeg',0
ext_gif db '.gif',0
ext_ico db '.ico',0
ext_webp db '.webp',0
ext_wasm db '.wasm',0
ext_pdf db '.pdf',0

mime_table:
	dq ext_html, mime_text_html, mime_text_html_len
	dq ext_htm, mime_text_html, mime_text_html_len
	dq ext_css, mime_text_css, mime_text_css_len
	dq ext_js, mime_text_js, mime_text_js_len
	dq ext_mjs, mime_text_js, mime_text_js_len
	dq ext_json, mime_json, mime_json_len
	dq ext_txt, mime_text_plain, mime_text_plain_len
	dq ext_xml, mime_xml, mime_xml_len
	dq ext_svg, mime_svg, mime_svg_len
	dq ext_png, mime_png, mime_png_len
	dq ext_jpg, mime_jpeg, mime_jpeg_len
	dq ext_jpeg, mime_jpeg, mime_jpeg_len
	dq ext_gif, mime_gif, mime_gif_len
	dq ext_ico, mime_ico, mime_ico_len
	dq ext_webp, mime_webp, mime_webp_len
	dq ext_wasm, mime_wasm, mime_wasm_len
	dq ext_pdf, mime_pdf, mime_pdf_len
	dq 0

http_exec_header:
	db 'HTTP/1.1 200 OK',13,10
	db 'Content-Type: text/plain',13,10
	db 'X-Content-Type-Options: nosniff',13,10
	db 'X-Frame-Options: DENY',13,10
	db 'Referrer-Policy: no-referrer',13,10
	db "Content-Security-Policy: default-src 'self'",13,10
	db 'Connection: close',13,10,13,10
http_exec_header_len = $ - http_exec_header

slashChars db "/",0

error404Msg db "Not Found: The requested URL was not found on this server."
error404Msg_len = $ - error404Msg

err_sockfpm_mssg db "502 Bad Gateway: PHP-FPM is not reachable."
err_sockfpm_mssg_len = $ - err_sockfpm_mssg

http_502_header:
		db 'HTTP/1.1 502 Bad Gateway',13,10
        db 'Content-Type: text/plain',13,10
        db 'X-Content-Type-Options: nosniff',13,10
        db 'X-Frame-Options: DENY',13,10
        db 'Referrer-Policy: no-referrer',13,10
        db "Content-Security-Policy: default-src 'self'",13,10
        db 'Connection: close',13,10,13,10
http_502_header_len = $ - http_502_header

http_400_bad_request:
		db 'HTTP/1.1 400 Bad Request',13,10
        db 'Content-Type: text/plain',13,10
        db 'X-Content-Type-Options: nosniff',13,10
        db 'X-Frame-Options: DENY',13,10
        db 'Referrer-Policy: no-referrer',13,10
        db "Content-Security-Policy: default-src 'self'",13,10
        db 'Connection: close',13,10,13,10
http_400_bad_request_len = $ - http_400_bad_request

http_405_header:
		db 'HTTP/1.1 405 Method Not Allowed',13,10
		db 'Allow: GET, HEAD, POST, PUT, PATCH, DELETE',13,10
		db 'Content-Type: text/plain',13,10
		db 'X-Content-Type-Options: nosniff',13,10
		db 'X-Frame-Options: DENY',13,10
		db 'Referrer-Policy: no-referrer',13,10
		db "Content-Security-Policy: default-src 'self'",13,10
		db 'Connection: close',13,10,13,10
http_405_header_len = $ - http_405_header

http_404_header:
		db 'HTTP/1.1 404 Not Found',13,10
        db 'Content-Type: text/plain',13,10
        db 'X-Content-Type-Options: nosniff',13,10
        db 'X-Frame-Options: DENY',13,10
        db 'Referrer-Policy: no-referrer',13,10
        db "Content-Security-Policy: default-src 'self'",13,10
        db 'Connection: close',13,10,13,10
http_404_header_len = $ - http_404_header

http_403_header:
		db 'HTTP/1.1 403 Forbidden',13,10
        db 'Content-Type: text/plain',13,10
        db 'X-Content-Type-Options: nosniff',13,10
        db 'X-Frame-Options: DENY',13,10
        db 'Referrer-Policy: no-referrer',13,10
        db "Content-Security-Policy: default-src 'self'",13,10
        db 'Connection: close',13,10,13,10
http_403_header_len = $ - http_403_header

http_413_header:
		db 'HTTP/1.1 413 Payload Too Large',13,10
        db 'Content-Type: text/plain',13,10
        db 'X-Content-Type-Options: nosniff',13,10
        db 'X-Frame-Options: DENY',13,10
        db 'Referrer-Policy: no-referrer',13,10
        db "Content-Security-Policy: default-src 'self'",13,10
        db 'Connection: close',13,10,13,10
http_413_header_len = $ - http_413_header

http_503_header:
		db 'HTTP/1.1 503 Service Unavailable',13,10
        db 'Content-Type: text/plain',13,10
        db 'X-Content-Type-Options: nosniff',13,10
        db 'X-Frame-Options: DENY',13,10
        db 'Referrer-Policy: no-referrer',13,10
        db "Content-Security-Policy: default-src 'self'",13,10
        db 'Connection: close',13,10,13,10
http_503_header_len = $ - http_503_header

http_504_header:
		db 'HTTP/1.1 504 Gateway Timeout',13,10
        db 'Content-Type: text/plain',13,10
        db 'X-Content-Type-Options: nosniff',13,10
        db 'X-Frame-Options: DENY',13,10
        db 'Referrer-Policy: no-referrer',13,10
        db "Content-Security-Policy: default-src 'self'",13,10
        db 'Connection: close',13,10,13,10
http_504_header_len = $ - http_504_header

error400Msg db "Bad Request: malformed or unsafe request line."
error400Msg_len = $ - error400Msg

error403Msg db "Forbidden: dotfiles and symlinks are not served."
error403Msg_len = $ - error403Msg

error405Msg db "Method Not Allowed: method is not supported for this resource."
error405Msg_len = $ - error405Msg

error413Msg db "Payload Too Large: request body exceeds configured size limit."
error413Msg_len = $ - error413Msg

err_php_too_large_msg db "503: response exceeds configured size limit."
err_php_too_large_msg_len = $ - err_php_too_large_msg

err_php_timeout_msg db "504 Gateway Timeout: PHP-FPM did not respond in time."
err_php_timeout_msg_len = $ - err_php_timeout_msg

err_php_gateway_msg db "502 Bad Gateway: invalid response from PHP-FPM."
err_php_gateway_msg_len = $ - err_php_gateway_msg

err_static_too_large_msg db "503: response exceeds configured size limit."
err_static_too_large_msg_len = $ - err_static_too_large_msg

err_too_many_conns_msg db "503 Service Unavailable: too many active connections."
err_too_many_conns_msg_len = $ - err_too_many_conns_msg

err_socket_msg db "http: socket() failed",10
err_socket_msg_len = $ - err_socket_msg
err_bind_msg db "http: bind() failed (port in use or permission denied)",10
err_bind_msg_len = $ - err_bind_msg
err_listen_msg db "http: listen() failed",10
err_listen_msg_len = $ - err_listen_msg
err_privilege_msg db "http: failed to drop privileges to www-data",10
err_privilege_msg_len = $ - err_privilege_msg
err_exec_fork_msg db "http: fork() failed while running executable",10
err_exec_fork_msg_len = $ - err_exec_fork_msg
err_exec_pipe_msg db "http: pipe() failed while running executable",10
err_exec_pipe_msg_len = $ - err_exec_pipe_msg

static_php_index_path db 'index.php'
static_html_index_path db 'index.html'

default_docroot db '/var/www/html/'
default_docroot_len = $ - default_docroot
index_html_name db 'index.html',0
index_php_name db 'index.php',0

;; built at startup from default_docroot or server.conf "docroot"
docrootPath rb 256
docrootLen dq 0
indexHtmlPath rb 256
indexPhpPath rb 256
indexPhpPathLen dq 0

http_html_header:  
			db 'HTTP/1.1 200 OK',13,10
            db 'Connection: close',13,10,13,10
http_html_header_len = $ - http_html_header

del db 0xa, 0 ;; not used anywhere _ its new line character!

sockaddr:
	db 1, 0 ;; af_unix = 1
	db "/run/php/php-fpm.sock", 0

sockaddr_alt:
	db 1, 0 ;; af_unix = 1
	db "/run/php/php8.4-fpm.sock", 0

;; last-resort socket for php-fpm started by a normal user (no root / no systemd)
sockaddr_tmp:
	db 1, 0 ;; af_unix = 1
	db "/tmp/php-fpm.sock", 0

;; first slot can be replaced when server.conf sets fpm_socket
fpmSockets dq sockaddr, sockaddr_alt, sockaddr_tmp, 0

fcgi_begin_headers:
	db 1 ;; version = 1
	db 1 ;; type its variable
	db 0 ;; requestB1 = 0
	db 1 ;; requestB0 = 1
	db 0 ;; contentLnegthB1 = 0
	db 8 ;; contentLnegthB0 = 8
	db 0 ;; padding length = 0
	db 0 ;; reserved = 0
fcgi_begin_headers_length = $ - fcgi_begin_headers

;; https://fastcgi-archives.github.io/FastCGI_Specification.html#S5.1
fcgi_begin:
	db 0 ;; high byte roleB1
	db 1 ;; low byte roleB0
	db 0 ;; flags
	db 5 dup(0) ;;
fcgi_begin_length = $ - fcgi_begin
	
key_script_filename db "SCRIPT_FILENAME"
key_request_uri db "REQUEST_URI"
key_request_uri_len = $ - key_request_uri
key_query_string db "QUERY_STRING"
key_query_string_len = $ - key_query_string
key_fcgi_request_method db "REQUEST_METHOD"
key_fcgi_request_method_len = $ - key_fcgi_request_method
key_fcgi_content_length db "CONTENT_LENGTH"
key_fcgi_content_length_len = $ - key_fcgi_content_length
key_fcgi_content_type db "CONTENT_TYPE"
key_fcgi_content_type_len = $ - key_fcgi_content_type
empty_string db 0

fcgi_params_2:
	db 14 ;; key length
	db 3 ;; value length

	db "REQUEST_METHOD"
	db "GET" 
fcgi_params_length_2 = $ - fcgi_params_2

fcgi_params_3:
	db 14 ;; key length
	db 1 ;; value length

	db "CONTENT_LENGTH"
	db "0" 
fcgi_params_length_3 = $ - fcgi_params_3

fcgi_params_4:
	db 15 ;; key length
	db 8 ;; value length

	db "SERVER_PROTOCOL"
	db "HTTP/1.1" 
fcgi_params_length_4 = $ - fcgi_params_4

fcgi_params_5:
	db 17  ;; key length
	db 7 ;; value length

	db "GATEWAY_INTERFACE"
	db "CGI/1.1" 
fcgi_params_length_5 = $ - fcgi_params_5

fcgi_params_7:
	db 11 ;; key length
	db 9 ;; value length

	db "SERVER_NAME"
	db "localhost" 
fcgi_params_length_7 = $ - fcgi_params_7

fcgi_end_params:
	db 1
	db 4
	db 0
	db 1
	dd 0
fcgi_end_params_length = $ - fcgi_end_params

fcgi_stdin:
	db 1
	db 5
	db 0
	db 1
	dd 0
fcgi_stdin_length = $ - fcgi_stdin

;; --- large uninitialized buffers (kept last so they live in .bss) ---
configBuf rb configBufSize
phpRecBuf rb phpRecBufSize
phpCgiBuf rb phpCgiBufSize
requestBodyBuf rb 1048576
exec_fwd_buf rb 4096
fcgiDynParamBuf rb 16384
portStrBuf rb 32
staticHeaderBuf rb 512
