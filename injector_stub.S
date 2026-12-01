# cria do zero com o conteúdo exato
cat > injector_stub.S << 'EOF'
    .text
    .align 4
    .global _oll_pthread_bootstrap
    .private_extern _oll_pthread_bootstrap

_oll_pthread_bootstrap:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    stp     x19, x20, [sp, #-16]!
    stp     x21, x22, [sp, #-16]!

    mov     x19, x0                 // path
    mov     x20, x1                 // pthread_t_ptr
    mov     x21, x3                 // dlopen
    mov     x22, x4                 // pause

    mov     x0, x20
    blr     x2                      // _pthread_set_self

    mov     x0, x19
    mov     w1, #2                  // RTLD_NOW
    blr     x21                     // dlopen

    blr     x22                     // pause
    ret
EOF

# confirma o nome exato e adiciona
ls -la injector_stub.S
git add injector_stub.S
git status --short   # deve mostrar: A  injector_stub.S
git commit -m "fix: adiciona injector_stub.S na raiz"
git push origin main