// perf_compare - Go twin of benchmarks/xlang/perf_compare.miko.
//
// Same body as the Miko side: multiply, modulo by a compile-time constant, divide
// by a compile-time constant, and a branch on the loop counter's parity. Both
// compilers are free to turn the constant modulo into a multiply-and-shift - that
// is a legitimate implementation difference and part of what the ratio reports.
package main

import (
	"fmt"
	"os"
	"strconv"
)

func mix(n int64) int64 {
	var acc int64 = 1
	var i int64 = 1

	for i <= n {
		acc = acc + (i*3)%97
		if i%2 == 0 {
			acc = acc - i/3
		} else {
			acc = acc + i/5
		}
		i = i + 1
	}
	return acc
}

func main() {
	rounds := int64(8)
	if len(os.Args) >= 2 {
		parsed, err := strconv.ParseInt(os.Args[1], 10, 64)
		if err == nil {
			rounds = parsed
		}
	}

	var total int64
	for r := int64(0); r < rounds; r++ {
		total = total + mix(20000000)
	}
	fmt.Println(total)
}
