// Does the same as read.odin with mime/multipart and net/url of Go.
package main

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
	"mime"
	"mime/multipart"
	"net/url"
	"os"
	"strings"
)

func readBlock(in io.Reader) ([]byte, bool) {
	var size uint32
	if binary.Read(in, binary.LittleEndian, &size) != nil {
		return nil, false
	}
	block := make([]byte, size)
	_, err := io.ReadFull(in, block)
	return block, err == nil
}

func readMultipart(contentType string, body []byte) (string, error) {
	_, params, err := mime.ParseMediaType(contentType)
	if err != nil {
		return "", err
	}
	parts, reader := "ok", multipart.NewReader(bytes.NewReader(body), params["boundary"])
	for {
		part, err := reader.NextRawPart()
		if err == io.EOF {
			return parts, nil
		}
		if err != nil {
			return "", err
		}
		_, names, err := mime.ParseMediaType(part.Header.Get("Content-Disposition"))
		if err != nil {
			return "", err
		}
		contents, err := io.ReadAll(part)
		if err != nil {
			return "", err
		}
		filename, isFile := names["filename"]
		if filename = fmt.Sprintf("=%x", filename); !isFile {
			filename = ""
		}
		parts += fmt.Sprintf(" %x|%s|%x|%x", names["name"], filename, part.Header.Get("Content-Type"), contents)
	}
}

// Go gives the fields by name, so their order is lost.
func readURLEncoded(body []byte) (string, error) {
	values, err := url.ParseQuery(string(body))
	if err != nil {
		return "", err
	}
	parts := "ok"
	for name, texts := range values {
		for _, text := range texts {
			parts += fmt.Sprintf(" %x|||%x", name, text)
		}
	}
	return parts, nil
}

func main() {
	in, out := bufio.NewReader(os.Stdin), bufio.NewWriter(os.Stdout)
	defer out.Flush()
	for {
		contentType, ok := readBlock(in)
		if !ok {
			return
		}
		body, _ := readBlock(in)
		read := readURLEncoded
		if string(contentType) != "application/x-www-form-urlencoded" {
			read = func(body []byte) (string, error) { return readMultipart(string(contentType), body) }
		}
		parts, err := read(body)
		if err != nil {
			parts = "no " + strings.ReplaceAll(err.Error(), "\n", " ")
		}
		fmt.Fprintln(out, parts)
	}
}
