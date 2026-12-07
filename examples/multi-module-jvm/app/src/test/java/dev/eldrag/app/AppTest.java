package dev.eldrag.app;

import org.junit.Assert;
import org.junit.Test;

public class AppTest {
    @Test
    public void rendersCrossModuleJavaAndKotlinOutput() {
        String json = AppLauncher.render("eldrag");
        Assert.assertTrue(json.contains("Welcome, Eldrag"));
        Assert.assertTrue(json.contains("\"status\":\"ok\""));
    }
}
