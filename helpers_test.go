// Copyright The gittuf Authors
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"testing"

	"github.com/gittuf/gittuf/experimental/gittuf"
	"github.com/gittuf/gittuf/pkg/gitinterface"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestGetGittufWantsAndHaves(t *testing.T) {
	t.Parallel()

	tmpDir := t.TempDir()
	gitRepo := gitinterface.CreateTestGitRepository(t, tmpDir, false)

	emptyTreeID, err := gitinterface.NewTreeBuilder(gitRepo).WriteTreeFromEntries(nil)
	require.NoError(t, err)

	rslTip, err := gitRepo.Commit(emptyTreeID, "refs/gittuf/reference-state-log", "Initial RSL entry\n", false)
	require.NoError(t, err)
	policyTip, err := gitRepo.Commit(emptyTreeID, "refs/gittuf/policy", "Initial policy\n", false)
	require.NoError(t, err)

	otherTip := "1111111111111111111111111111111111111111"
	newRefTip := "2222222222222222222222222222222222222222"

	repo, err := gittuf.LoadRepository(tmpDir)
	require.NoError(t, err)

	tests := map[string]struct {
		remoteTips    map[string]string
		expectedWants map[string]string
		expectedHaves []string
	}{
		"all local refs up to date": {
			remoteTips: map[string]string{
				"refs/gittuf/reference-state-log": rslTip.String(),
				"refs/gittuf/policy":              policyTip.String(),
			},
			expectedWants: map[string]string{},
			expectedHaves: []string{rslTip.String(), policyTip.String()},
		},
		"outdated local ref": {
			remoteTips: map[string]string{
				"refs/gittuf/reference-state-log": otherTip,
				"refs/gittuf/policy":              policyTip.String(),
			},
			expectedWants: map[string]string{
				"refs/gittuf/reference-state-log": otherTip,
			},
			expectedHaves: []string{rslTip.String(), policyTip.String()},
		},
		"missing local ref alongside up-to-date local refs": {
			remoteTips: map[string]string{
				"refs/gittuf/reference-state-log": rslTip.String(),
				"refs/gittuf/policy":              policyTip.String(),
				"refs/gittuf/attestations":        newRefTip,
			},
			expectedWants: map[string]string{
				"refs/gittuf/attestations": newRefTip,
			},
			expectedHaves: []string{rslTip.String(), policyTip.String()},
		},
		"missing local ref alongside outdated local ref": {
			remoteTips: map[string]string{
				"refs/gittuf/reference-state-log": otherTip,
				"refs/gittuf/attestations":        newRefTip,
			},
			expectedWants: map[string]string{
				"refs/gittuf/reference-state-log": otherTip,
				"refs/gittuf/attestations":        newRefTip,
			},
			expectedHaves: []string{rslTip.String()},
		},
		"no local gittuf refs yet": {
			remoteTips: map[string]string{
				"refs/gittuf/attestations": newRefTip,
			},
			expectedWants: map[string]string{
				"refs/gittuf/attestations": newRefTip,
			},
			expectedHaves: []string{},
		},
	}

	for name, tc := range tests {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			wants, haves, err := getGittufWantsAndHaves(repo, tc.remoteTips)
			require.NoError(t, err)
			assert.Equal(t, tc.expectedWants, wants)
			assert.ElementsMatch(t, tc.expectedHaves, haves)
		})
	}
}
