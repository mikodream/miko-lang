/* float_loop - C twin of benchmarks/xlang/float_loop.miko.
 *
 * Prints the f64 cast to long long plus a boolean, matching the other
 * implementations line for line. printf("%f") and Miko's to_string_f64 disagree on
 * digits, and the agreement check is byte-for-byte.
 */
#include <stdio.h>
#include <stdlib.h>
#include <math.h>

int main(int argc, char **argv) {
    long long n = argc >= 2 ? atoll(argv[1]) : 5000000LL;

    double acc = 1.0;
    for (long long i = 0; i < n; i++) {
        acc = acc + 1.0000001;
        if (acc > 100000000.0) {
            acc = acc / 3.0;
        }
    }

    printf("%lld\n", (long long)acc);
    /* "true"/"false", not 1/0: Miko, Go and Rust all print booleans in that form,
     * and the cross-language agreement check is byte-for-byte. C has no boolean
     * printf conversion, so the string is chosen here explicitly. */
    printf("%s\n", sqrt(acc) > 0.0 ? "true" : "false");
    return 0;
}
