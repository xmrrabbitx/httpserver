get_url:
	;; rsi = URL start, rdx = URL length (request-line target).
	;; Decodes %XX in the path, rejects invalid/unsafe paths and
	;; dotfiles, normalizes '.', '//' and '..' segments, and builds
	;; rootPathBuff = docroot + normalized relative path.
	;; Returns with rbx = path length including trailing NUL.
	;; Jumps to error_400_bad_request / error_403_forbidden on failure.

	max_url_len = 900

	push rbp
	push r12
	push r13
	push r14
	push r15

	mov r12, rsi                    ;; URL start
	mov r13, rdx                    ;; URL length
	test r13, r13
	jz gu_bad

	;; absolute-form: http://host/path
	cmp r13, 7
	jb gu_origin
	cmp byte [r12], 'h'
	jne gu_origin
	cmp byte [r12+1], 't'
	jne gu_origin
	cmp byte [r12+2], 't'
	jne gu_origin
	cmp byte [r12+3], 'p'
	jne gu_origin
	cmp byte [r12+4], ':'
	jne gu_origin
	cmp byte [r12+5], '/'
	jne gu_origin
	cmp byte [r12+6], '/'
	jne gu_origin

	;; find the '/' beginning the path after the authority
	lea r14, [r12+7]
	lea rax, [r12+r13]              ;; end of URL
gu_abs_slash:
	cmp r14, rax
	jae gu_bad
	cmp byte [r14], '/'
	je gu_path_ready
	inc r14
	jmp gu_abs_slash

gu_origin:
	cmp byte [r12], '/'
	jne gu_bad
	mov r14, r12                    ;; path starts at leading '/'

gu_path_ready:
	;; full request URI (path + query) for FastCGI REQUEST_URI
	mov rbp, r12
	add rbp, r13
	sub rbp, r14                    ;; URI length
	lea rdi, [requestUriBuff]
	mov rsi, r14
	mov rcx, rbp
	rep movsb
	mov byte [rdi], 0
	lea rax, [requestUriBuff]
	mov [requestUriPtr], rax
	mov [requestUriLen], rbp

	;; raw path after leading '/', cut at '?'
	lea rsi, [r14+1]
	lea rax, [r14+rbp]              ;; end of URI
	xor r8, r8
gu_find_q:
	lea rcx, [rsi+r8]
	cmp rcx, rax
	jae gu_q_done
	cmp byte [rsi+r8], '?'
	je gu_q_done
	inc r8
	jmp gu_find_q
gu_q_done:
	cmp r8, max_url_len
	ja gu_bad

	;; percent-decode the path into decodedPathBuf
	lea rdi, [decodedPathBuf]
	xor r9, r9
gu_decode:
	cmp r9, r8
	jae gu_decode_done
	movzx eax, byte [rsi+r9]
	inc r9
	cmp al, '%'
	jne gu_dec_raw
	;; need two hex digits
	mov rax, r8
	sub rax, r9
	cmp rax, 2
	jb gu_bad
	movzx eax, byte [rsi+r9]
	call url_hex_nibble
	test eax, eax
	js gu_bad
	shl eax, 4
	mov r10d, eax
	movzx eax, byte [rsi+r9+1]
	call url_hex_nibble
	test eax, eax
	js gu_bad
	or r10d, eax
	add r9, 2
	mov eax, r10d
gu_dec_raw:
	test al, al
	jz gu_bad
	cmp al, 0x20
	jb gu_bad
	cmp al, 0x7f
	je gu_bad
	cmp al, 92                       ;; backslash
	je gu_bad
	stosb
	jmp gu_decode
gu_decode_done:
	lea r14, [decodedPathBuf]
	mov r15, rdi
	sub r15, r14                     ;; decoded length

	;; normalize path segments into normalizedPathBuf
	lea rsi, [decodedPathBuf]
	lea rdi, [normalizedPathBuf]
	xor r9, r9                       ;; input index
	xor r10, r10                     ;; output length
gu_seg_loop:
	cmp r9, r15
	jae gu_norm_done
gu_skip_slashes:
	cmp r9, r15
	jae gu_norm_done
	cmp byte [rsi+r9], '/'
	jne gu_seg_begin
	inc r9
	jmp gu_skip_slashes
gu_seg_begin:
	mov r11, r9                      ;; segment start
gu_seg_scan:
	cmp r9, r15
	jae gu_seg_end
	cmp byte [rsi+r9], '/'
	je gu_seg_end
	inc r9
	jmp gu_seg_scan
gu_seg_end:
	mov rcx, r9
	sub rcx, r11                     ;; segment length
	test rcx, rcx
	jz gu_seg_loop
	;; "." -> skip
	cmp rcx, 1
	jne gu_not_dot
	cmp byte [rsi+r11], '.'
	je gu_seg_loop
gu_not_dot:
	;; ".." -> reject
	cmp rcx, 2
	jne gu_not_dotdot
	cmp byte [rsi+r11], '.'
	jne gu_not_dotdot
	cmp byte [rsi+r11+1], '.'
	je gu_bad
gu_not_dotdot:
	;; dotfile / hidden path segment -> 403
	cmp byte [rsi+r11], '.'
	je gu_forbidden
	;; append '/' between segments
	test r10, r10
	jz gu_copy_seg
	mov byte [rdi+r10], '/'
	inc r10
gu_copy_seg:
	lea rax, [rsi+r11]
	xor rbp, rbp
gu_copy_loop:
	cmp rbp, rcx
	jae gu_seg_loop
	mov dl, [rax+rbp]
	mov [rdi+r10], dl
	inc r10
	inc rbp
	jmp gu_copy_loop
gu_norm_done:
	mov [normalizedPathLen], r10
	mov byte [normalizedPathBuf+r10], 0

	;; build rootPathBuff = docroot + normalized relative path
	lea rdi, [rootPathBuff]
	lea rsi, [docrootPath]
	mov rcx, [docrootLen]
	rep movsb
	lea rsi, [normalizedPathBuf]
	mov rcx, r10
	rep movsb
	mov byte [rdi], 0
	mov rbx, [docrootLen]
	add rbx, r10
	inc rbx                          ;; length including NUL

	;; reject symlinks inside the document root
	call check_no_symlink
	test rax, rax
	jnz gu_forbidden

	pop r15
	pop r14
	pop r13
	pop r12
	pop rbp
	ret

gu_bad:
	pop r15
	pop r14
	pop r13
	pop r12
	pop rbp
	jmp error_400_bad_request
gu_forbidden:
	pop r15
	pop r14
	pop r13
	pop r12
	pop rbp
	jmp error_403_forbidden

;; ---------------------------------------------------------------
;; url_hex_nibble: al = hex digit; returns eax = 0..15 or -1.
;; ---------------------------------------------------------------
url_hex_nibble:
	cmp al, '0'
	jb uh_bad
	cmp al, '9'
	jbe uh_digit
	cmp al, 'A'
	jb uh_bad
	cmp al, 'F'
	jbe uh_upper
	cmp al, 'a'
	jb uh_bad
	cmp al, 'f'
	ja uh_bad
	sub eax, 'a' - 10
	ret
uh_upper:
	sub eax, 'A' - 10
	ret
uh_digit:
	sub eax, '0'
	ret
uh_bad:
	mov eax, -1
	ret
