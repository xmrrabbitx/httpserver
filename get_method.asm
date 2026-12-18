get_method:
	;; Recognizes the supported methods from methodBuf/methodLen.
	;; Sets isGet/isHead and returns; unsupported methods -> 405.
	mov byte [isGet], 0
	mov byte [isHead], 0

	lea rdi, [methodBuf]
	mov rcx, [methodLen]
	lea rsi, [lit_method_get]
	mov rdx, 3
	call str_eq
	test rax, rax
	jz gm_try_head
	mov byte [isGet], 1
	ret
gm_try_head:
	lea rdi, [methodBuf]
	mov rcx, [methodLen]
	lea rsi, [lit_method_head]
	mov rdx, 4
	call str_eq
	test rax, rax
	jz gm_try_post
	mov byte [isHead], 1
	ret
gm_try_post:
	lea rdi, [methodBuf]
	mov rcx, [methodLen]
	lea rsi, [lit_method_post]
	mov rdx, 4
	call str_eq
	test rax, rax
	jnz gm_ok
	lea rdi, [methodBuf]
	mov rcx, [methodLen]
	lea rsi, [lit_method_put]
	mov rdx, 3
	call str_eq
	test rax, rax
	jnz gm_ok
	lea rdi, [methodBuf]
	mov rcx, [methodLen]
	lea rsi, [lit_method_patch]
	mov rdx, 5
	call str_eq
	test rax, rax
	jnz gm_ok
	lea rdi, [methodBuf]
	mov rcx, [methodLen]
	lea rsi, [lit_method_delete]
	mov rdx, 6
	call str_eq
	test rax, rax
	jnz gm_ok
	jmp error_405_method_not_allowed
gm_ok:
	ret

lit_method_get db 'GET'
lit_method_head db 'HEAD'
lit_method_post db 'POST'
lit_method_put db 'PUT'
lit_method_patch db 'PATCH'
lit_method_delete db 'DELETE'
