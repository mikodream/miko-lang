// str_build - Go twin of benchmarks/xlang/str_build.miko.
//
// strings.Builder is Go's amortised-append path, the counterpart of append_str.
// The appended byte is derived from the accumulated state (a constant payload lets
// the compiler fold the loop away) and mapped through the same 95-character
// alphabet as every other column, so len() counts the same thing everywhere.
package main

import (
	"fmt"
	"os"
	"strconv"
	"strings"
)

const alphabet = " !\"#$%&~()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[~]^_~abcdefghijklmnopqrstuvwxyz{|}~"

func main() {
	n := int64(400000)
	if len(os.Args) >= 2 {
		parsed, err := strconv.ParseInt(os.Args[1], 10, 64)
		if err == nil {
			n = parsed
		}
	}

	var b strings.Builder
	state := int64(1)
	for i := int64(0); i < n; i++ {
		state = (state*31 + i) % 1000000007
		b.WriteByte(alphabet[state%95])
	}
	fmt.Println(b.Len())
	fmt.Println(state)
}
