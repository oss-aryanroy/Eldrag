package dev.eldrag.bench.app;

import org.junit.Assert;
import org.junit.Test;

public class AppTest {
    @Test
    public void verifyEndToEndOutput() {
        String json = BenchMain.execute("eldrag");
        Assert.assertTrue(json.contains("\"target\":\"eldrag\""));
        Assert.assertTrue(json.contains("Service12(Eldrag"));
    }
}
