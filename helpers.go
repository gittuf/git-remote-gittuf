// Copyright The gittuf Authors
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"bufio"
	"bytes"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"

	"github.com/gittuf/git-remote-gittuf/internal/common/set"
	"github.com/gittuf/gittuf/experimental/gittuf"
	"github.com/gittuf/gittuf/pkg/gitstore"
)

type logWriteCloser struct {
	name        string
	writeCloser io.WriteCloser
}

func (l *logWriteCloser) Write(p []byte) (int, error) {
	prefix := fmt.Sprintf("writing to %s", l.name)

	trimmed := bytes.TrimSpace(p)
	if len(trimmed) != len(p) {
		prefix += " (space trimmed)"
	}

	prefix += ":"

	log(prefix, string(trimmed))
	return l.writeCloser.Write(p)
}

func (l *logWriteCloser) Close() error {
	return l.writeCloser.Close()
}

type logReadCloser struct {
	name       string
	readCloser io.ReadCloser
}

func (l *logReadCloser) Read(p []byte) (int, error) {
	n, err := l.readCloser.Read(p)

	prefix := fmt.Sprintf("reading from %s", l.name)

	trimmed := bytes.TrimSpace(p)
	if len(trimmed) != len(p) {
		prefix += " (space trimmed)"
	}

	prefix += ":"

	log(prefix, string(trimmed))
	return n, err
}

func (l *logReadCloser) Close() error {
	return l.readCloser.Close()
}

type logScanner struct {
	name    string
	scanner *bufio.Scanner
}

func (l *logScanner) Buffer(buf []byte, maxN int) {
	l.scanner.Buffer(buf, maxN)
}

func (l *logScanner) Bytes() []byte {
	b := l.scanner.Bytes()

	prefix := fmt.Sprintf("scanner %s returned", l.name)

	trimmed := bytes.TrimSpace(b)
	if len(trimmed) != len(b) {
		prefix += " (space trimmed)"
	}

	prefix += ":"

	log(prefix, b, string(trimmed))
	return b
}

func (l *logScanner) Err() error {
	return l.scanner.Err()
}

func (l *logScanner) Scan() bool {
	return l.scanner.Scan()
}

func (l *logScanner) Split(split bufio.SplitFunc) {
	l.scanner.Split(split)
}

func (l *logScanner) Text() string {
	t := l.scanner.Text()

	prefix := fmt.Sprintf("scanner %s returned", l.name)

	trimmed := strings.TrimSpace(t)
	if len(trimmed) != len(t) {
		prefix += " (space trimmed)"
	}

	prefix += ":"

	log(prefix, trimmed)
	return t
}

func log(messages ...any) {
	if len(messages) == 0 {
		return
	}
	fmtStr := "%v"
	for i := 1; i < len(messages); i++ {
		fmtStr += " %v"
	}
	fmtStr += "\n"
	if logFile != nil {
		fmt.Fprintf(logFile, fmtStr, messages...) //nolint:gosec
	}
}

func packetEncode(str string) []byte {
	return []byte(fmt.Sprintf("%04x%s", 4+len(str), str))
}

// parseRefAdvertisement reads the ref and its tip out of pkt, a packet from an
// ls-refs response with its four byte length prefix still attached. ok is false
// when pkt doesn't carry an "<oid> <ref>" advertisement, which covers the
// flush, delimiter and end of read packets: splitPacket hands those back as
// tokens of their own and they have no payload.
func parseRefAdvertisement(pkt []byte) (ref, tip string, ok bool) {
	if len(pkt) < 4 {
		return "", "", false
	}

	refAd := strings.TrimSpace(string(pkt[4:]))

	// If the gittuf ref is the very first, then there will be additional
	// information in the output after a null byte. However, this is unlikely as
	// HEAD is typically the first.
	if i := strings.IndexByte(refAd, '\x00'); i > 0 {
		refAd = refAd[:i] // drop everything from null byte onwards
	}

	refAdSplit := strings.Split(refAd, " ")
	if len(refAdSplit) < 2 {
		return "", "", false
	}

	return refAdSplit[1], refAdSplit[0], true
}

func getGittufWantsAndHaves(repo *gittuf.Repository, remoteTips map[string]string) (map[string]string, []string, error) {
	wants := map[string]string{}
	currentTips := set.NewSet[string]()
	for remoteRef, tip := range remoteTips {
		currentTip, err := repo.GetGitRepository().GetReference(remoteRef)
		if err != nil {
			return nil, nil, err
		}

		if currentTip.String() != tip {
			wants[remoteRef] = tip
		}
		currentTips.Add(currentTip.String())
	}

	return wants, currentTips.Contents(), nil
}

func getSSHCommand(repo *gittuf.Repository) ([]string, error) {
	sshCmd := os.Getenv("GIT_SSH_COMMAND")
	if len(sshCmd) != 0 {
		return strings.Split(sshCmd, " "), nil
	}

	sshCmd = os.Getenv("GIT_SSH")
	if len(sshCmd) != 0 {
		return []string{sshCmd}, nil
	}

	sshCmd, ok, err := repo.GetGitRepository().LookupConfig(gitstore.ConfigCoreSSHCommand)
	if err != nil {
		return nil, err
	}
	if ok {
		return strings.Split(sshCmd, " "), nil
	}

	return []string{"ssh"}, nil
}

func testSSH(sshCmd []string, host string) error {
	command := append(sshCmd, "-T", host)           //nolint:gocritic
	cmd := exec.Command(command[0], command[1:]...) //nolint:gosec
	if output, err := cmd.CombinedOutput(); err != nil {
		if cmd.ProcessState.ExitCode() == 255 {
			// with GitHub, we see exit code 1 while with GitLab and BitBucket,
			// we see exit code 0
			return fmt.Errorf("%s: %s", err.Error(), bytes.TrimSpace(output))
		}
	}
	return nil
}
