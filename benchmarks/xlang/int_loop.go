// int_loop - Go twin of benchmarks/xlang/int_loop.miko.
//
// The body is a multiply-accumulate with a modular reduction, NOT `sum += i`.
// A plain integer reduction over a runtime bound is replaced by its closed form
// n(n-1)/2 by LLVM; measured on this host the plain version gave a 4x-scale ratio of
// 0.90 (Miko) and 0.92 (clang) - four times the work, the same time. A modular
// reduction has no closed form, so the loop survives everywhere.
package main

import (
	"fmt"
	"os"
	"strconv"
)

func main() {
	n := int64(100000000)
	if len(os.Args) >= 2 {
		parsed, err := strconv.ParseInt(os.Args[1], 10, 64)
		if err == nil {
			n = parsed
		}
	}

	sum := int64(1)
	for i := int64(0); i < n; i++ {
		sum = (sum*3 + i) % 1000000007
	}
	fmt.Println(sum)
}
