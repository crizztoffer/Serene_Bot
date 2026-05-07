import os
import aiohttp
import discord
from discord import app_commands

AI_URL = os.getenv(
    "SERENE_AI_URL",
    "https://sereneai-production-55f6.up.railway.app"
)


@app_commands.command(
    name="talk",
    description="Talk with Serene about anything."
)
@app_commands.describe(
    text_input="Your message or question for Serene."
)
async def command(
    interaction: discord.Interaction,
    text_input: str
):

    await interaction.response.defer()

    player_name = interaction.user.display_name

    payload = {
        "input": f"{player_name}: {text_input}"
    }

    try:

        timeout = aiohttp.ClientTimeout(
            total=45
        )

        async with aiohttp.ClientSession(
            timeout=timeout
        ) as session:

            async with session.post(
                f"{AI_URL}/debug-generate",
                json=payload
            ) as response:

                if response.status != 200:

                    await interaction.followup.send(
                        f"Serene burtated. "
                        f"(HTTP {response.status})"
                    )

                    return

                data = await response.json()

                serene_response = data.get(
                    "response",
                    "something just burtated"
                )

                await interaction.followup.send(
                    f"**{player_name}:** "
                    f"{text_input}\n\n"
                    f"**Serene:** "
                    f"{serene_response}"
                )

    except aiohttp.ClientError as e:

        await interaction.followup.send(
            "Could not connect to Serene.\n"
            f"`{e}`"
        )

    except Exception as e:

        await interaction.followup.send(
            "Serene experienced a catastrophic "
            "burtation.\n"
            f"`{e}`"
        )
