/* str_scan - C twin of benchmarks/xlang/str_scan.miko.
 *
 * Reads the file at run time for the same reason as every other implementation: a
 * literal lets the compiler see the constant length and hoist the length out of the
 * loop, which hides the per-byte cost this benchmark exists to measure.
 *
 * Length is taken once into n before the scan. Calling strlen inside the loop is
 * exactly the historical Miko defect; the C side is written the correct way so the
 * ratio moves when Miko regresses rather than both sides being slow.
 */
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    const char *path = argc >= 2 ? argv[1] : "benchmarks/str_scan.txt";
    long long scans = argc >= 3 ? atoll(argv[2]) : 20;

    FILE *file = fopen(path, "rb");
    if (!file) {
        fprintf(stderr, "read failed: %s\n", path);
        return 1;
    }
    if (fseek(file, 0, SEEK_END) != 0) { fclose(file); return 1; }
    long long size = ftell(file);
    if (size < 0) { fclose(file); return 1; }
    rewind(file);

    unsigned char *data = (unsigned char *)malloc((size_t)size);
    if (!data) { fclose(file); return 1; }
    if ((long long)fread(data, 1, (size_t)size, file) != size) { free(data); fclose(file); return 1; }
    fclose(file);

    long long total = 0;
    long long n = size;
    for (long long round = 0; round < scans; round++) {
        for (long long i = 0; i < n; i++) {
            total += (long long)data[i];
        }
    }

    printf("%lld\n", n);
    printf("%lld\n", total);
    free(data);
    return 0;
}
