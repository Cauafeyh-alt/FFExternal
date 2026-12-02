#ifndef OLL_INJECTOR_HPP
#define OLL_INJECTOR_HPP

#ifdef __cplusplus
extern "C" {
#endif

int oll_inject(const char* target_proc, const char* dylib_path);

#ifdef __cplusplus
}
#endif

#endif // OLL_INJECTOR_HPP