// Copyright The gittuf Authors
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"testing"

	"github.com/stretchr/testify/assert"
)

func TestParseRefAdvertisement(t *testing.T) {
	rslTip := "d2f3cbb0a2c47b24ab3b9a8ae1c5c4de28b21f7a"

	tests := map[string]struct {
		pkt         string
		expectedRef string
		expectedTip string
		expectedOK  bool
	}{
		"ref advertisement": {
			pkt:         packetEncodeString(rslTip + " refs/gittuf/reference-state-log\n"),
			expectedRef: "refs/gittuf/reference-state-log",
			expectedTip: rslTip,
			expectedOK:  true,
		},
		"ref advertisement with capabilities after the null byte": {
			pkt:         packetEncodeString(rslTip + " refs/gittuf/reference-state-log\x00agent=git/2.51.0 object-format=sha1\n"),
			expectedRef: "refs/gittuf/reference-state-log",
			expectedTip: rslTip,
			expectedOK:  true,
		},
		"flush packet": {
			pkt: "0000",
		},
		"delimiter packet": {
			pkt: "0001",
		},
		"end of read packet": {
			pkt: "0002",
		},
		"packet with an empty payload": {
			pkt: "0004",
		},
		"packet whose payload has no space": {
			pkt: packetEncodeString("unexpected\n"),
		},
		"packet shorter than its length prefix": {
			pkt: "00",
		},
	}

	for name, test := range tests {
		t.Run(name, func(t *testing.T) {
			ref, tip, ok := parseRefAdvertisement([]byte(test.pkt))
			assert.Equal(t, test.expectedOK, ok)
			assert.Equal(t, test.expectedRef, ref)
			assert.Equal(t, test.expectedTip, tip)
		})
	}
}

func packetEncodeString(str string) string {
	return string(packetEncode(str))
}
