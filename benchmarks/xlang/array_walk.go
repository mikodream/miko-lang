// array_walk - Go twin of benchmarks/xlang/array_walk.miko.
//
// An indexed loop rather than `range`, because the Miko side indexes with xs[j].
// `range` over an array is a different code shape in Go and would compare two
// different traversals; the point of the pair is that both do the same one.
package main

import (
	"fmt"
	"os"
	"strconv"
)

func main() {
	rounds := int64(2000000)
	if len(os.Args) >= 2 {
		parsed, err := strconv.ParseInt(os.Args[1], 10, 64)
		if err == nil {
			rounds = parsed
		}
	}

	var xs [256]int64
	for i := 0; i < 256; i++ {
		xs[i] = int64(i)
	}

	var total int64
	n := int64(len(xs))
	for r := int64(0); r < rounds; r++ {
		for j := int64(0); j < n; j++ {
			total += xs[j]
		}
	}

	fmt.Println(n)
	fmt.Println(total)
}
