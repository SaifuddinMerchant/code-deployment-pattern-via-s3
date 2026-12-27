package example;

import java.io.InputStream;
import java.io.OutputStream;

public final class Handler {
    public void handleRequest(InputStream ignored, OutputStream unused) {
        System.out.println("cd-pattern-via-s3-lambda - Automated deploy from GitHub!");
    }
}
