check_space_url:

        cmp byte [ rsi + rcx ], 0 ;; end of request line before any space = malformed
        je error_400_bad_request

        cmp byte [ rsi + rcx ], ' '
        je get_url

        inc rcx ;; mov to the next byte

        jmp check_space_url

