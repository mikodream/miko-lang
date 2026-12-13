// float_loop - Go twin of benchmarks/xlang/float_loop.miko.
//
// Prints the f64 as an int64 plus a boolean, matching the Miko side line for line.
// The formatted double is deliberately not printed: Go's %v and Miko's
// to_string_f64 disagree on digits for this value, and the cross-language check is
// a byte-for-byte equality assertion.
package main

import (
	"fmt"
	"os"
	"strconv"
)

func main() {
	n := int64(5000000)
	if len(os.Args) >= 2 {
		parsed, err := strconv.ParseInt(os.Args[1], 10, 64)
		if err == nil {
			n = parsed
		}
	}

	acc := 1.0
	for i := int64(0); i < n; i++ {
		acc = acc + 1.0000001
		if acc > 100000000.0 {
			acc = acc / 3.0
		}
	}

	fmt.Println(int64(acc))
	fmt.Println(acc > 0.0)
}
