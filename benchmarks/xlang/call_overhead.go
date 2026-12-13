// call_overhead - Go twin of benchmarks/xlang/call_overhead.miko.
//
// step is given a real body rather than returning its argument, so the compiler
// cannot inline it into nothing. Both sides keep the same call shape: one argument,
// one return, no recursion.
package main

import (
	"fmt"
	"os"
	"strconv"
)

//go:noinline
func step(x int64) int64 {
	return x*3 + 1
}

func main() {
	n := int64(20000000)
	if len(os.Args) >= 2 {
		parsed, err := strconv.ParseInt(os.Args[1], 10, 64)
		if err == nil {
			n = parsed
		}
	}

	var acc int64
	for i := int64(0); i < n; i++ {
		acc = step(acc%1000 + i%7)
	}
	fmt.Println(acc)
}
