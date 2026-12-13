/* int_loop - C twin of benchmarks/xlang/int_loop.miko.
 *
 * Modular multiply-accumulate, not `sum += i`: LLVM substitutes the closed form
 * n(n-1)/2 for a plain integer reduction, which made 4x the work cost the same time
 * (measured 4x-ratio 0.90 on Miko, 0.92 on clang). A modular reduction has no
 * closed form, so the loop survives at every optimisation level.
 *
 * One source, two compilers at -O2. They are separate columns because the same
 * source at the same level differed by 64% between gcc and clang on this host.
 */
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    long long n = argc >= 2 ? atoll(argv[1]) : 100000000LL;

    long long sum = 1;
    for (long long i = 0; i < n; i++) {
        sum = (sum * 3 + i) % 1000000007LL;
    }
    printf("%lld\n", sum);
    return 0;
}
