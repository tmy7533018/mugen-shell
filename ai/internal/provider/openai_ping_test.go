package provider

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"
)

func modelsServer(status int) *httptest.Server {
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(status)
		if status == http.StatusOK {
			w.Write([]byte(`{"data":[{"id":"m"}]}`))
		}
	}))
}

func TestOpenAIPing(t *testing.T) {
	ctx := context.Background()

	dead := modelsServer(http.StatusOK)
	deadURL := dead.URL + "/v1"
	dead.Close()

	live := modelsServer(http.StatusOK)
	defer live.Close()
	broken := modelsServer(http.StatusServiceUnavailable)
	defer broken.Close()

	notFound := modelsServer(http.StatusNotFound)
	defer notFound.Close()

	cases := []struct {
		name string
		o    *OpenAI
		want bool
	}{
		{"keyless unreachable", NewOpenAI(deadURL, "", nil), false},
		{"keyless live", NewOpenAI(live.URL+"/v1", "", nil), true},
		{"keyless 503", NewOpenAI(broken.URL+"/v1", "", nil), false},
		{"keyless fixed models, no /models", NewOpenAI(notFound.URL+"/v1", "", []string{"m"}), true},
		{"keyless 404 without fixed models", NewOpenAI(notFound.URL+"/v1", "", nil), false},
		{"keyed unreachable", NewOpenAI(deadURL, "sk-x", nil), true},
	}
	for _, c := range cases {
		if got := c.o.Ping(ctx); got != c.want {
			t.Errorf("%s: Ping = %v, want %v", c.name, got, c.want)
		}
	}
}
