www_data_permission:
	;; only drop privileges when started as root; non-root runs keep their uid
	mov rax, 102 ;; getuid
	syscall
	test rax, rax
	jnz www_data_permission_ret

	;; set/change group id to 33 which is www-data group id
	mov rax, 106 ;; setgid syscall
	mov rdi, 33
	syscall
	test rax, rax
	js privilege_drop_failed

	;; set/change user id to 33 which is www-data id
	mov rax, 105 ;; setuid syscall
	mov rdi, 33
	syscall
	test rax, rax
	js privilege_drop_failed
www_data_permission_ret:
	ret

